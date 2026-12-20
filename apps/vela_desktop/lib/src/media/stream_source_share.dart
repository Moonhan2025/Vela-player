import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'stream_rule_adapter.dart';
import 'stream_rule_import.dart';

enum StreamSourceShareItemKind { reference, content }

enum StreamSourceShareInputKind { fileJson, kazumiLink, velaLink }

enum StreamSourceShareStatus { ok, partial, empty, rejected, cancelled }

enum StreamSourceSharePreviewStatus { ok, partial, rejected, cancelled }

enum StreamSourceShareIssueCode {
  invalidInput('输入无效'),
  invalidJson('规则 JSON 无效'),
  invalidEncoding('分享链接编码无效'),
  tooLarge('输入超过安全长度限制'),
  tooManyItems('规则数量超过安全限制'),
  contentTooLarge('规则内容超过安全长度限制'),
  contentTooDeep('规则内容嵌套过深或节点过多'),
  invalidRule('规则内容无效'),
  invalidFieldType('规则字段类型无效'),
  duplicate('规则重复'),
  cancelled('操作已取消'),
  referenceInvalid('公共引用无效'),
  referenceNotApproved('公共引用未获批准'),
  invalidReferenceName('公共引用文件名必须为原根 name.json'),
  privateOrIntranetHost('目标属于私服或内网地址'),
  insecureScheme('仅允许 HTTPS 公共地址'),
  credentialField('规则包含账号或凭据字段'),
  credentialValue('规则包含账号或凭据内容'),
  signatureParameter('规则包含签名参数'),
  headerField('规则包含请求头字段'),
  proxyField('规则包含代理字段'),
  pathField('规则包含本机路径字段'),
  historyField('规则包含历史记录字段'),
  preferenceField('规则包含偏好设置字段'),
  unknownField('规则包含未知字段'),
  dangerousValue('规则包含危险内容'),
  notRedistributable('声明不允许再分发'),
  notVerified('声明尚未验证'),
  missingLicenseAttribution('缺少许可署名'),
  revisionDrift('修订发生漂移'),
  requiresReauthorization('需要重新授权'),
  invalidShareSchema('分享文档格式不受支持');

  const StreamSourceShareIssueCode(this.message);

  final String message;
}

abstract interface class StreamSourceShareCancellation {
  bool get isCancelled;
}

final class StreamSourceShareCancelToken implements StreamSourceShareCancellation {
  bool _cancelled = false;

  @override
  bool get isCancelled => _cancelled;

  void cancel() {
    _cancelled = true;
  }
}

final class StreamSourceShareCandidate {
  const StreamSourceShareCandidate({
    required this.name,
    required this.version,
    required this.useNativePlayer,
    required this.antiCrawlerEnabled,
    required this.author,
    required this.lastUpdate,
    this.enabled = false,
    this.reference,
    this.content,
    this.redistributable = false,
    this.verified = false,
    this.licenseName,
    this.licenseNotice,
  });

  final String name;
  final String version;
  final bool useNativePlayer;
  final bool antiCrawlerEnabled;
  final String author;
  final String lastUpdate;
  final bool enabled;
  final String? reference;
  final Object? content;
  final bool redistributable;
  final bool verified;
  final String? licenseName;
  final String? licenseNotice;
}

final class StreamSourceShareItem {
  const StreamSourceShareItem({
    required this.name,
    required this.version,
    required this.useNativePlayer,
    required this.antiCrawlerEnabled,
    required this.author,
    required this.lastUpdate,
    required this.kind,
    required this.revision,
    this.enabled,
    this.reference,
    this.licenseName,
    this.licenseNotice,
    this.content,
  });

  final String name;
  final String version;
  final bool useNativePlayer;
  final bool antiCrawlerEnabled;
  final String author;
  final String lastUpdate;
  final StreamSourceShareItemKind kind;
  final String revision;
  final bool? enabled;
  final String? reference;
  final String? licenseName;
  final String? licenseNotice;
  final Map<String, Object?>? content;

  Map<String, Object?> toJson() => <String, Object?>{
    'name': name,
    'version': version,
    'useNativePlayer': useNativePlayer,
    'antiCrawlerEnabled': antiCrawlerEnabled,
    'author': author,
    'lastUpdate': lastUpdate,
    if (enabled != null) 'enabled': enabled,
    'revision': revision,
    if (kind == StreamSourceShareItemKind.reference) 'reference': reference,
    if (kind == StreamSourceShareItemKind.content) ...<String, Object?>{
      'license': <String, Object?>{
        'name': licenseName,
        if (licenseNotice != null && licenseNotice!.isNotEmpty)
          'notice': licenseNotice,
      },
      'content': content,
    },
  };

  @override
  String toString() =>
      'StreamSourceShareItem(${kind.name}, revision=$revision)';
}

final class StreamSourceShareExclusion {
  const StreamSourceShareExclusion({
    required this.index,
    required this.reasons,
  });

  final int index;
  final List<StreamSourceShareIssueCode> reasons;

  Map<String, Object?> toJson() => <String, Object?>{
    'index': index,
    'reasons': reasons.map((reason) => reason.name).toList(growable: false),
  };

  @override
  String toString() =>
      'StreamSourceShareExclusion($index, ${reasons.map((reason) => reason.name).join(',')})';
}

final class StreamSourceShareExportResult {
  const StreamSourceShareExportResult({
    required this.status,
    required this.items,
    required this.excluded,
    required this.issues,
    this.fileText,
    this.payloadText,
    this.velaLink,
    this.kazumiLink,
  });

  final StreamSourceShareStatus status;
  final List<StreamSourceShareItem> items;
  final List<StreamSourceShareExclusion> excluded;
  final List<StreamSourceShareIssueCode> issues;
  final String? fileText;
  final String? payloadText;
  final String? velaLink;
  final String? kazumiLink;

  bool get ok =>
      status == StreamSourceShareStatus.ok ||
      status == StreamSourceShareStatus.partial;

  @override
  String toString() =>
      'StreamSourceShareExportResult(${status.name}, items=${items.length}, '
      'excluded=${excluded.length})';
}

final class StreamSourceSharePreviewItem {
  const StreamSourceSharePreviewItem({
    required this.name,
    required this.version,
    required this.useNativePlayer,
    required this.antiCrawlerEnabled,
    required this.author,
    required this.lastUpdate,
    required this.kind,
    required this.revision,
    required this.warnings,
    this.enabled,
    this.reference,
    this.licenseName,
    this.licenseNotice,
    this.content,
  });

  final String name;
  final String version;
  final bool useNativePlayer;
  final bool antiCrawlerEnabled;
  final String author;
  final String lastUpdate;
  final StreamSourceShareItemKind kind;
  final String revision;
  final List<StreamSourceShareIssueCode> warnings;
  final bool? enabled;
  final String? reference;
  final String? licenseName;
  final String? licenseNotice;
  final Map<String, Object?>? content;

  bool get previewOnly => true;

  bool get referenceInvalid =>
      warnings.contains(StreamSourceShareIssueCode.referenceInvalid);

  bool get revisionDrift =>
      warnings.contains(StreamSourceShareIssueCode.revisionDrift);

  bool get requiresReauthorization =>
      warnings.contains(StreamSourceShareIssueCode.requiresReauthorization);

  Map<String, Object?> toJson() => <String, Object?>{
    'name': name,
    'version': version,
    'useNativePlayer': useNativePlayer,
    'antiCrawlerEnabled': antiCrawlerEnabled,
    'author': author,
    'lastUpdate': lastUpdate,
    if (enabled != null) 'enabled': enabled,
    'kind': kind.name,
    'revision': revision,
    'previewOnly': true,
    'warnings': warnings.map((reason) => reason.name).toList(growable: false),
    if (reference != null) 'reference': reference,
    if (licenseName != null)
      'license': <String, Object?>{
        'name': licenseName,
        if (licenseNotice != null && licenseNotice!.isNotEmpty)
          'notice': licenseNotice,
      },
    if (content != null) 'content': content,
  };

  @override
  String toString() =>
      'StreamSourceSharePreviewItem(${kind.name}, warnings=${warnings.length})';
}

final class StreamSourceSharePreviewResult {
  const StreamSourceSharePreviewResult({
    required this.status,
    required this.inputKind,
    required this.items,
    required this.excluded,
    required this.issues,
  });

  final StreamSourceSharePreviewStatus status;
  final StreamSourceShareInputKind inputKind;
  final List<StreamSourceSharePreviewItem> items;
  final List<StreamSourceShareExclusion> excluded;
  final List<StreamSourceShareIssueCode> issues;

  bool get previewOnly => true;

  bool get automaticExecutionAllowed => false;

  bool get networkAccessAllowed => false;

  Map<String, Object?> toJson() => <String, Object?>{
    'status': status.name,
    'inputKind': inputKind.name,
    'previewOnly': true,
    'automaticExecutionAllowed': false,
    'networkAccessAllowed': false,
    'items': items.map((item) => item.toJson()).toList(growable: false),
    'excluded': excluded.map((item) => item.toJson()).toList(growable: false),
    'issues': issues.map((reason) => reason.name).toList(growable: false),
  };

  @override
  String toString() =>
      'StreamSourceSharePreviewResult(${status.name}, '
      'items=${items.length}, excluded=${excluded.length})';
}

final class _ShareCancelled implements Exception {
  const _ShareCancelled();
}

const Set<String> _topLevelRuleFields = <String>{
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

const Set<String> _searchApiConfigFields = <String>{
  'request',
  'listPath',
  'namePath',
  'sourcePath',
  'sourceTemplate',
};

const Set<String> _chapterApiConfigFields = <String>{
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

const Set<String> _requestFields = <String>{
  'method',
  'url',
  'query',
  'bodyType',
  'body',
  'data',
};

const Set<String> _episodePageFields = <String>{
  'url',
  'method',
  'query',
};

const Set<String> _shareItemFields = <String>{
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

const Set<String> _licenseFields = <String>{'name', 'notice'};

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
  RegExp(r'%(?:userprofile|appdata|localappdata|temp|tmp)%',
      caseSensitive: false),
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

bool _isUrlField(String key) =>
    key == 'baseURL' || key == 'searchURL' || key == 'sourceTemplate';

Set<StreamSourceShareIssueCode> _classifyKey(String key) {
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
      tokens.any((token) =>
          token == 'history' ||
          token == 'recent' ||
          token == 'resume' ||
          token == 'lastplayed')) {
    reasons.add(StreamSourceShareIssueCode.historyField);
  }
  if (joined.contains('preference') ||
      joined.contains('setting') ||
      tokens.any((token) =>
          token == 'preference' ||
          token == 'preferences' ||
          token == 'setting' ||
          token == 'settings' ||
          token == 'favorite' ||
          token == 'favorites' ||
          token == 'theme' ||
          token == 'layout')) {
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

bool _isSensitiveQueryKey(String key) {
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

void _scanUrlValue(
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
      final decodedValue = _safeDecodeQueryValue(rawValue);
      if (_isSensitiveQueryKey(decodedKey)) {
        reasons.add(StreamSourceShareIssueCode.signatureParameter);
      }
      reasons.addAll(_classifyKey(decodedKey));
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

String _safeDecodeQueryValue(String raw) {
  try {
    return Uri.decodeQueryComponent(raw);
  } catch (_) {
    return raw;
  }
}

void _scanPlainString(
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

void _checkCancellation(StreamSourceShareCancellation? cancellation) {
  if (cancellation?.isCancelled ?? false) {
    throw const _ShareCancelled();
  }
}

void _prescanLimits(
  Object? value,
  int depth,
  int maxDepth,
  int maxNodes,
  int maxContentBytes,
  StreamSourceShareCancellation? cancellation,
  Set<StreamSourceShareIssueCode> reasons,
  List<int> counter,
) {
  _checkCancellation(cancellation);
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
      _prescanLimits(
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
      _prescanLimits(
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

Map<String, Object?>? _sanitizeStringMap(
  Object? value,
  Set<StreamSourceShareIssueCode> reasons,
  StreamSourceShareCancellation? cancellation, {
  required bool isQuery,
  int depth = 1,
}) {
  if (value is! Map) {
    reasons.add(StreamSourceShareIssueCode.invalidFieldType);
    return null;
  }
  final result = <String, Object?>{};
  for (final entry in value.entries) {
    _checkCancellation(cancellation);
    final key = entry.key;
    if (key is! String || key.isEmpty || key.length > 128) {
      reasons.add(StreamSourceShareIssueCode.invalidFieldType);
      continue;
    }
    final keyReasons = _classifyKey(key);
    if (isQuery && _isSensitiveQueryKey(key)) {
      keyReasons.add(StreamSourceShareIssueCode.signatureParameter);
    }
    if (keyReasons.isNotEmpty) {
      reasons.addAll(keyReasons);
      continue;
    }
    if (key == 'headers' || key == 'header') {
      reasons.add(StreamSourceShareIssueCode.headerField);
      continue;
    }
    final valueItem = entry.value;
    if (valueItem is String) {
      _scanPlainString(valueItem, reasons);
      result[key] = valueItem;
    } else if (valueItem is num) {
      if (valueItem is double && !valueItem.isFinite) {
        reasons.add(StreamSourceShareIssueCode.invalidFieldType);
      } else {
        result[key] = valueItem;
      }
    } else if (valueItem is bool) {
      result[key] = valueItem;
    } else {
      reasons.add(StreamSourceShareIssueCode.invalidFieldType);
    }
    if (depth > 16) {
      reasons.add(StreamSourceShareIssueCode.contentTooDeep);
    }
  }
  return result;
}

Object? _sanitizeBodyTemplate(
  Object? value,
  Set<StreamSourceShareIssueCode> reasons,
  StreamSourceShareCancellation? cancellation,
) {
  _checkCancellation(cancellation);
  if (value == null || value is bool) return value;
  if (value is String) {
    _scanPlainString(value, reasons);
    return value;
  }
  if (value is num) {
    if (value is double && !value.isFinite) {
      reasons.add(StreamSourceShareIssueCode.invalidFieldType);
      return null;
    }
    return value;
  }
  if (value is List) {
    return <Object?>[
      for (final item in value)
        _sanitizeBodyTemplate(item, reasons, cancellation),
    ];
  }
  if (value is Map) {
    final result = <String, Object?>{};
    for (final entry in value.entries) {
      final key = entry.key;
      if (key is! String || key.isEmpty || key.length > 128) {
        reasons.add(StreamSourceShareIssueCode.invalidFieldType);
        continue;
      }
      final keyReasons = _classifyKey(key);
      if (keyReasons.isNotEmpty) {
        reasons.addAll(keyReasons);
        continue;
      }
      result[key] = _sanitizeBodyTemplate(
        entry.value,
        reasons,
        cancellation,
      );
    }
    return result;
  }
  reasons.add(StreamSourceShareIssueCode.invalidFieldType);
  return null;
}

Map<String, Object?>? _sanitizeRequestMap(
  Object? value,
  Set<StreamSourceShareIssueCode> reasons,
  StreamSourceShareCancellation? cancellation, {
  required bool episodePage,
}) {
  if (value is! Map) {
    reasons.add(StreamSourceShareIssueCode.invalidFieldType);
    return null;
  }
  final allowed = episodePage ? _episodePageFields : _requestFields;
  final result = <String, Object?>{};
  for (final entry in value.entries) {
    _checkCancellation(cancellation);
    final key = entry.key;
    if (key is! String) {
      reasons.add(StreamSourceShareIssueCode.invalidFieldType);
      continue;
    }
    if (!allowed.contains(key)) {
      final classified = _classifyKey(key);
      reasons.addAll(classified);
      reasons.add(StreamSourceShareIssueCode.unknownField);
      continue;
    }
    final fieldValue = entry.value;
    switch (key) {
      case 'method':
        if (fieldValue is! String) {
          reasons.add(StreamSourceShareIssueCode.invalidFieldType);
        } else {
          final method = fieldValue.trim().toUpperCase();
          if (method != 'GET' && method != 'POST') {
            reasons.add(StreamSourceShareIssueCode.invalidRule);
          } else {
            result[key] = fieldValue;
          }
        }
        break;
      case 'url':
        if (fieldValue is! String) {
          reasons.add(StreamSourceShareIssueCode.invalidFieldType);
        } else {
          _scanUrlValue(fieldValue, reasons);
          result[key] = fieldValue;
        }
        break;
      case 'query':
        final sanitized = _sanitizeStringMap(
          fieldValue,
          reasons,
          cancellation,
          isQuery: true,
        );
        if (sanitized != null) result[key] = sanitized;
        break;
      case 'bodyType':
        if (fieldValue is! String) {
          reasons.add(StreamSourceShareIssueCode.invalidFieldType);
        } else if (!<String>{
          'json',
          'form',
          'urlencoded',
          'form-urlencoded',
          'application/x-www-form-urlencoded',
        }.contains(fieldValue.trim().toLowerCase())) {
          reasons.add(StreamSourceShareIssueCode.invalidRule);
        } else {
          result[key] = fieldValue;
        }
        break;
      case 'body':
      case 'data':
        result[key] = _sanitizeBodyTemplate(
          fieldValue,
          reasons,
          cancellation,
        );
        break;
    }
  }
  return result;
}

Map<String, Object?>? _sanitizeSearchApiConfig(
  Object? value,
  Set<StreamSourceShareIssueCode> reasons,
  StreamSourceShareCancellation? cancellation,
) {
  if (value is! Map) {
    reasons.add(StreamSourceShareIssueCode.invalidFieldType);
    return null;
  }
  final result = <String, Object?>{};
  for (final entry in value.entries) {
    _checkCancellation(cancellation);
    final key = entry.key;
    if (key is! String) {
      reasons.add(StreamSourceShareIssueCode.invalidFieldType);
      continue;
    }
    if (!_searchApiConfigFields.contains(key)) {
      final classified = _classifyKey(key);
      reasons.addAll(classified);
      reasons.add(StreamSourceShareIssueCode.unknownField);
      continue;
    }
    final fieldValue = entry.value;
    switch (key) {
      case 'request':
        final sanitized = _sanitizeRequestMap(
          fieldValue,
          reasons,
          cancellation,
          episodePage: false,
        );
        if (sanitized != null) result[key] = sanitized;
        break;
      case 'sourceTemplate':
        if (fieldValue is! String) {
          reasons.add(StreamSourceShareIssueCode.invalidFieldType);
        } else {
          _scanUrlValue(fieldValue, reasons, allowEmpty: true);
          result[key] = fieldValue;
        }
        break;
      case 'listPath':
      case 'namePath':
      case 'sourcePath':
        if (fieldValue is! String) {
          reasons.add(StreamSourceShareIssueCode.invalidFieldType);
        } else {
          _scanPlainString(fieldValue, reasons);
          result[key] = fieldValue;
        }
        break;
    }
  }
  return result;
}

Map<String, Object?>? _sanitizeChapterApiConfig(
  Object? value,
  Set<StreamSourceShareIssueCode> reasons,
  StreamSourceShareCancellation? cancellation,
) {
  if (value is! Map) {
    reasons.add(StreamSourceShareIssueCode.invalidFieldType);
    return null;
  }
  final result = <String, Object?>{};
  for (final entry in value.entries) {
    _checkCancellation(cancellation);
    final key = entry.key;
    if (key is! String) {
      reasons.add(StreamSourceShareIssueCode.invalidFieldType);
      continue;
    }
    if (!_chapterApiConfigFields.contains(key)) {
      final classified = _classifyKey(key);
      reasons.addAll(classified);
      reasons.add(StreamSourceShareIssueCode.unknownField);
      continue;
    }
    final fieldValue = entry.value;
    switch (key) {
      case 'request':
        final sanitized = _sanitizeRequestMap(
          fieldValue,
          reasons,
          cancellation,
          episodePage: false,
        );
        if (sanitized != null) result[key] = sanitized;
        break;
      case 'episodePage':
        final sanitized = _sanitizeRequestMap(
          fieldValue,
          reasons,
          cancellation,
          episodePage: true,
        );
        if (sanitized != null) result[key] = sanitized;
        break;
      case 'format':
        if (fieldValue is! String) {
          reasons.add(StreamSourceShareIssueCode.invalidFieldType);
        } else {
          final format = fieldValue.trim().toLowerCase();
          if (format != 'nested' && format != 'delimited') {
            reasons.add(StreamSourceShareIssueCode.invalidRule);
          } else {
            result[key] = fieldValue;
          }
        }
        break;
      case 'roadSeparator':
      case 'episodeSeparator':
      case 'fieldSeparator':
        if (fieldValue is! String) {
          reasons.add(StreamSourceShareIssueCode.invalidFieldType);
        } else if (fieldValue.length > 16) {
          reasons.add(StreamSourceShareIssueCode.invalidRule);
        } else {
          _scanPlainString(fieldValue, reasons);
          result[key] = fieldValue;
        }
        break;
      default:
        if (fieldValue is! String) {
          reasons.add(StreamSourceShareIssueCode.invalidFieldType);
        } else {
          _scanPlainString(fieldValue, reasons);
          result[key] = fieldValue;
        }
        break;
    }
  }
  return result;
}

final class _SanitizeOutcome {
  const _SanitizeOutcome({this.content, this.reasons = const <StreamSourceShareIssueCode>[]});

  final Map<String, Object?>? content;
  final List<StreamSourceShareIssueCode> reasons;
}

_SanitizeOutcome _sanitizeRuleContent(
  Object? raw, {
  required String expectedName,
  required String expectedVersion,
  required int maxDepth,
  required int maxNodes,
  required int maxContentBytes,
  required StreamSourceShareCancellation? cancellation,
}) {
  final reasons = <StreamSourceShareIssueCode>{};
  _checkCancellation(cancellation);
  Object? value = raw;
  if (raw is StreamRuleDocument) value = raw.payload;
  if (value is! Map) {
    return const _SanitizeOutcome(
      reasons: <StreamSourceShareIssueCode>[
        StreamSourceShareIssueCode.invalidRule,
      ],
    );
  }
  _prescanLimits(
    value,
    1,
    maxDepth,
    maxNodes,
    maxContentBytes,
    cancellation,
    reasons,
    <int>[0],
  );
  if (reasons.isNotEmpty) {
    return _SanitizeOutcome(reasons: reasons.toList(growable: false));
  }
  try {
    final encoded = jsonEncode(value);
    if (utf8.encode(encoded).length > maxContentBytes) {
      reasons.add(StreamSourceShareIssueCode.contentTooLarge);
    }
  } catch (_) {
    reasons.add(StreamSourceShareIssueCode.invalidFieldType);
  }
  if (reasons.isNotEmpty) {
    return _SanitizeOutcome(reasons: reasons.toList(growable: false));
  }
  final result = <String, Object?>{};
  for (final entry in value.entries) {
    _checkCancellation(cancellation);
    final key = entry.key;
    if (key is! String) {
      reasons.add(StreamSourceShareIssueCode.invalidFieldType);
      continue;
    }
    if (!_topLevelRuleFields.contains(key)) {
      final classified = _classifyKey(key);
      reasons.addAll(classified);
      reasons.add(StreamSourceShareIssueCode.unknownField);
      continue;
    }
    final fieldValue = entry.value;
    switch (key) {
      case 'useNativePlayer':
      case 'antiCrawlerEnabled':
      case 'muliSources':
      case 'useWebview':
        if (fieldValue is! bool) {
          reasons.add(StreamSourceShareIssueCode.invalidFieldType);
        } else {
          result[key] = fieldValue;
        }
        break;
      case 'searchApiConfig':
        final sanitized = _sanitizeSearchApiConfig(
          fieldValue,
          reasons,
          cancellation,
        );
        if (sanitized != null) result[key] = sanitized;
        break;
      case 'chapterApiConfig':
        final sanitized = _sanitizeChapterApiConfig(
          fieldValue,
          reasons,
          cancellation,
        );
        if (sanitized != null) result[key] = sanitized;
        break;
      default:
        if (fieldValue is! String) {
          reasons.add(StreamSourceShareIssueCode.invalidFieldType);
        } else {
          if (_isUrlField(key)) {
            _scanUrlValue(fieldValue, reasons);
          } else {
            _scanPlainString(fieldValue, reasons);
          }
          result[key] = fieldValue;
        }
        break;
    }
  }
  if (reasons.isEmpty) {
    final name = result['name'];
    final version = result['version'];
    if (name is! String || name != expectedName) {
      reasons.add(StreamSourceShareIssueCode.invalidRule);
    }
    if (version is! String || version != expectedVersion) {
      reasons.add(StreamSourceShareIssueCode.invalidRule);
    }
  }
  if (reasons.isNotEmpty) {
    return _SanitizeOutcome(reasons: reasons.toList(growable: false));
  }
  return _SanitizeOutcome(content: result);
}

String _canonicalJson(Object? value) {
  Object? normalize(Object? current) {
    if (current is Map) {
      final keys = current.keys.map((key) => key.toString()).toList()..sort();
      final map = <String, Object?>{};
      for (final key in keys) {
        map[key] = normalize(current[key]);
      }
      return map;
    }
    if (current is List) {
      return current.map(normalize).toList(growable: false);
    }
    return current;
  }

  return jsonEncode(normalize(value));
}

String _revisionForItemValues({
  required String name,
  required String version,
  required bool useNativePlayer,
  required bool antiCrawlerEnabled,
  required String author,
  required String lastUpdate,
  String? reference,
  String? licenseName,
  String? licenseNotice,
  Map<String, Object?>? content,
}) {
  final body = <String, Object?>{
    'name': name,
    'version': version,
    'useNativePlayer': useNativePlayer,
    'antiCrawlerEnabled': antiCrawlerEnabled,
    'author': author,
    'lastUpdate': lastUpdate,
    'reference': ?reference,
    if (content != null) 'license': <String, Object?>{
      'name': licenseName,
      if (licenseNotice != null && licenseNotice.isNotEmpty)
        'notice': licenseNotice,
    },
    'content': ?content,
  };
  return sha256.convert(utf8.encode(_canonicalJson(body))).toString();
}

bool _validateMetadataString(
  String value,
  Set<StreamSourceShareIssueCode> reasons, {
  required int maxLength,
  required bool allowEmpty,
  bool nameField = false,
}) {
  if (value.isEmpty) {
    if (!allowEmpty) reasons.add(StreamSourceShareIssueCode.invalidInput);
    return false;
  }
  if (value.length > maxLength) {
    reasons.add(StreamSourceShareIssueCode.tooLarge);
    return false;
  }
  final before = reasons.length;
  _scanPlainString(value, reasons, maxLength: maxLength);
  if (nameField &&
      (value.contains('/') ||
          value.contains('\\') ||
          value.contains('..') ||
          value.trim() != value)) {
    reasons.add(StreamSourceShareIssueCode.pathField);
  }
  return reasons.length == before;
}

List<StreamSourceShareIssueCode> _validateReference(
  String reference,
  String expectedName,
) {
  final reasons = <StreamSourceShareIssueCode>{};
  final trimmed = reference.trim();
  if (reference != trimmed) {
    reasons.add(StreamSourceShareIssueCode.referenceInvalid);
  }
  if (trimmed.isEmpty || trimmed.length > 2048) {
    reasons.add(StreamSourceShareIssueCode.referenceInvalid);
    return reasons.toList(growable: false);
  }
  if (RegExp(r'[\x00-\x20\x7f\\<>"]').hasMatch(trimmed)) {
    reasons.add(StreamSourceShareIssueCode.dangerousValue);
    reasons.add(StreamSourceShareIssueCode.referenceInvalid);
  }
  _scanUrlValue(trimmed, reasons);
  final uri = Uri.tryParse(trimmed);
  if (uri == null) {
    reasons.add(StreamSourceShareIssueCode.referenceInvalid);
  } else {
    if (uri.query.isNotEmpty) {
      for (final pair in uri.query.split('&')) {
        final separator = pair.indexOf('=');
        final rawKey = separator < 0 ? pair : pair.substring(0, separator);
        final rawValue = separator < 0 ? '' : pair.substring(separator + 1);
        String decodedKey;
        try {
          decodedKey = Uri.decodeQueryComponent(rawKey);
        } catch (_) {
          decodedKey = rawKey;
        }
        final decodedValue = _safeDecodeQueryValue(rawValue);
        if (_isSensitiveQueryKey(decodedKey)) {
          reasons.add(StreamSourceShareIssueCode.signatureParameter);
        }
        reasons.addAll(_classifyKey(decodedKey));
        if (StreamRuleSafety.containsSecretValue(decodedValue)) {
          reasons.add(StreamSourceShareIssueCode.credentialValue);
        }
      }
      reasons.add(StreamSourceShareIssueCode.referenceInvalid);
    }
    if (uri.fragment.isNotEmpty) {
      reasons.add(StreamSourceShareIssueCode.referenceInvalid);
    }
    final segments = uri.pathSegments;
    if (segments.isEmpty || segments.last != '$expectedName.json') {
      reasons.add(StreamSourceShareIssueCode.invalidReferenceName);
      reasons.add(StreamSourceShareIssueCode.referenceInvalid);
    }
  }
  if (reasons.isNotEmpty) {
    reasons.add(StreamSourceShareIssueCode.referenceInvalid);
  }
  return reasons.toList(growable: false);
}

final class _ParsedShareItem {
  const _ParsedShareItem({
    required this.name,
    required this.version,
    required this.useNativePlayer,
    required this.antiCrawlerEnabled,
    required this.author,
    required this.lastUpdate,
    required this.kind,
    required this.revision,
    required this.warnings,
    this.enabled,
    this.reference,
    this.licenseName,
    this.licenseNotice,
    this.content,
  });

  final String name;
  final String version;
  final bool useNativePlayer;
  final bool antiCrawlerEnabled;
  final String author;
  final String lastUpdate;
  final StreamSourceShareItemKind kind;
  final String revision;
  final Set<StreamSourceShareIssueCode> warnings;
  final bool? enabled;
  final String? reference;
  final String? licenseName;
  final String? licenseNotice;
  final Map<String, Object?>? content;

  StreamSourceSharePreviewItem toPreviewItem() =>
      StreamSourceSharePreviewItem(
        name: name,
        version: version,
        useNativePlayer: useNativePlayer,
        antiCrawlerEnabled: antiCrawlerEnabled,
        author: author,
        lastUpdate: lastUpdate,
        kind: kind,
        revision: revision,
        warnings: List<StreamSourceShareIssueCode>.unmodifiable(warnings),
        enabled: enabled,
        reference: reference,
        licenseName: licenseName,
        licenseNotice: licenseNotice,
        content: content,
      );
}

final class _ParsedItemResult {
  const _ParsedItemResult({this.item, this.reasons = const <StreamSourceShareIssueCode>[]});

  final _ParsedShareItem? item;
  final List<StreamSourceShareIssueCode> reasons;
}

final class StreamSourceShareExporter {
  const StreamSourceShareExporter({
    this.maxItems = 64,
    this.maxContentBytes = 64 * 1024,
    this.maxDepth = 12,
    this.maxNodes = 2048,
  });

  final int maxItems;
  final int maxContentBytes;
  final int maxDepth;
  final int maxNodes;

  StreamSourceShareExportResult export({
    required List<StreamSourceShareCandidate> candidates,
    Set<int>? selectedIndexes,
    bool includeEnabledState = false,
    Set<String> approvedPublicReferences = const <String>{},
    StreamSourceShareCancellation? cancellation,
  }) {
    try {
      _checkCancellation(cancellation);
      if (candidates.length > maxItems) {
        return const StreamSourceShareExportResult(
          status: StreamSourceShareStatus.rejected,
          items: <StreamSourceShareItem>[],
          excluded: <StreamSourceShareExclusion>[],
          issues: <StreamSourceShareIssueCode>[
            StreamSourceShareIssueCode.tooManyItems,
          ],
        );
      }
      final selected = <int>[];
      if (selectedIndexes == null) {
        selected.addAll(<int>[for (var i = 0; i < candidates.length; i++) i]);
      } else {
        for (final index in selectedIndexes) {
          if (index < 0 || index >= candidates.length) {
            return const StreamSourceShareExportResult(
              status: StreamSourceShareStatus.rejected,
              items: <StreamSourceShareItem>[],
              excluded: <StreamSourceShareExclusion>[],
              issues: <StreamSourceShareIssueCode>[
                StreamSourceShareIssueCode.invalidInput,
              ],
            );
          }
        }
        for (var i = 0; i < candidates.length; i++) {
          if (selectedIndexes.contains(i)) selected.add(i);
        }
      }
      if (selected.isEmpty) {
        return const StreamSourceShareExportResult(
          status: StreamSourceShareStatus.empty,
          items: <StreamSourceShareItem>[],
          excluded: <StreamSourceShareExclusion>[],
          issues: <StreamSourceShareIssueCode>[],
        );
      }
      final items = <StreamSourceShareItem>[];
      final excluded = <StreamSourceShareExclusion>[];
      final seen = <String, List<({String version, String revision})>>{};
      final approved = approvedPublicReferences
          .map((reference) => reference.trim())
          .toSet();

      for (final index in selected) {
        _checkCancellation(cancellation);
        final candidate = candidates[index];
        final reasons = <StreamSourceShareIssueCode>{};
        _validateMetadataString(
          candidate.name,
          reasons,
          maxLength: 128,
          allowEmpty: false,
          nameField: true,
        );
        _validateMetadataString(
          candidate.version,
          reasons,
          maxLength: 64,
          allowEmpty: false,
        );
        _validateMetadataString(
          candidate.author,
          reasons,
          maxLength: 128,
          allowEmpty: false,
        );
        _validateMetadataString(
          candidate.lastUpdate,
          reasons,
          maxLength: 64,
          allowEmpty: true,
        );
        if (reasons.isNotEmpty) {
          excluded.add(
            StreamSourceShareExclusion(
              index: index,
              reasons: reasons.toList(growable: false),
            ),
          );
          continue;
        }
        final referenceRaw = candidate.reference?.trim();
        var referenceUnapproved = false;
        if (referenceRaw != null && referenceRaw.isNotEmpty) {
          final referenceReasons = _validateReference(
            candidate.reference!,
            candidate.name,
          );
          if (referenceReasons.isNotEmpty) {
            excluded.add(
              StreamSourceShareExclusion(
                index: index,
                reasons: referenceReasons,
              ),
            );
            continue;
          }
          if (approved.contains(referenceRaw)) {
            final revision = _revisionForItemValues(
              name: candidate.name,
              version: candidate.version,
              useNativePlayer: candidate.useNativePlayer,
              antiCrawlerEnabled: candidate.antiCrawlerEnabled,
              author: candidate.author,
              lastUpdate: candidate.lastUpdate,
              reference: referenceRaw,
            );
            final item = StreamSourceShareItem(
              name: candidate.name,
              version: candidate.version,
              useNativePlayer: candidate.useNativePlayer,
              antiCrawlerEnabled: candidate.antiCrawlerEnabled,
              author: candidate.author,
              lastUpdate: candidate.lastUpdate,
              kind: StreamSourceShareItemKind.reference,
              revision: revision,
              enabled: includeEnabledState ? candidate.enabled : null,
              reference: referenceRaw,
            );
            _addExportedItem(
              item: item,
              index: index,
              items: items,
              excluded: excluded,
              seen: seen,
            );
            continue;
          }
          reasons.add(StreamSourceShareIssueCode.referenceNotApproved);
          referenceUnapproved = true;
        }
        if (!candidate.redistributable) {
          reasons.add(StreamSourceShareIssueCode.notRedistributable);
        }
        if (!candidate.verified) {
          reasons.add(StreamSourceShareIssueCode.notVerified);
        }
        final licenseName = candidate.licenseName?.trim();
        final licenseNotice = candidate.licenseNotice?.trim();
        if (licenseName == null || licenseName.isEmpty) {
          reasons.add(StreamSourceShareIssueCode.missingLicenseAttribution);
        } else {
          _validateMetadataString(
            licenseName,
            reasons,
            maxLength: 64,
            allowEmpty: false,
          );
        }
        if (referenceUnapproved) {
          reasons.remove(StreamSourceShareIssueCode.referenceNotApproved);
        }
        if (licenseNotice != null && licenseNotice.isNotEmpty) {
          _validateMetadataString(
            licenseNotice,
            reasons,
            maxLength: 512,
            allowEmpty: true,
          );
        }
        _SanitizeOutcome? sanitized;
        if (candidate.content == null) {
          reasons.add(StreamSourceShareIssueCode.invalidRule);
        } else {
          sanitized = _sanitizeRuleContent(
            candidate.content,
            expectedName: candidate.name,
            expectedVersion: candidate.version,
            maxDepth: maxDepth,
            maxNodes: maxNodes,
            maxContentBytes: maxContentBytes,
            cancellation: cancellation,
          );
          reasons.addAll(sanitized.reasons);
        }
        if (sanitized != null &&
            sanitized.content != null &&
            reasons.isEmpty) {
          final sharedContent = <String, Object?>{
            ...sanitized.content!,
            'name': candidate.name,
            'version': candidate.version,
            'useNativePlayer': candidate.useNativePlayer,
            'antiCrawlerEnabled': candidate.antiCrawlerEnabled,
            'author': candidate.author,
            'lastUpdate': candidate.lastUpdate,
          };
          final imported = const StreamRuleImporter().importPayload(
            sharedContent,
          );
          if (imported.entries.length != 1 ||
              imported.entries.single.disposition !=
                  StreamRuleImportDisposition.added ||
              imported.entries.single.compiled == null) {
            reasons.add(StreamSourceShareIssueCode.invalidRule);
          } else {
            final revision = _revisionForItemValues(
              name: candidate.name,
              version: candidate.version,
              useNativePlayer: candidate.useNativePlayer,
              antiCrawlerEnabled: candidate.antiCrawlerEnabled,
              author: candidate.author,
              lastUpdate: candidate.lastUpdate,
              licenseName: licenseName,
              licenseNotice: licenseNotice,
              content: sharedContent,
            );
            final item = StreamSourceShareItem(
              name: candidate.name,
              version: candidate.version,
              useNativePlayer: candidate.useNativePlayer,
              antiCrawlerEnabled: candidate.antiCrawlerEnabled,
              author: candidate.author,
              lastUpdate: candidate.lastUpdate,
              kind: StreamSourceShareItemKind.content,
              revision: revision,
              enabled: includeEnabledState ? candidate.enabled : null,
              licenseName: licenseName,
              licenseNotice: licenseNotice == null || licenseNotice.isEmpty
                  ? null
                  : licenseNotice,
              content: sharedContent,
            );
            _addExportedItem(
              item: item,
              index: index,
              items: items,
              excluded: excluded,
              seen: seen,
            );
            continue;
          }
        }
        if (reasons.isEmpty) {
          reasons.add(StreamSourceShareIssueCode.invalidRule);
        }
        if (referenceUnapproved) {
          reasons.add(StreamSourceShareIssueCode.referenceNotApproved);
        }
        excluded.add(
          StreamSourceShareExclusion(
            index: index,
            reasons: reasons.toList(growable: false),
          ),
        );
      }

      if (items.isEmpty) {
        return StreamSourceShareExportResult(
          status: StreamSourceShareStatus.rejected,
          items: const <StreamSourceShareItem>[],
          excluded: List<StreamSourceShareExclusion>.unmodifiable(excluded),
          issues: const <StreamSourceShareIssueCode>[],
        );
      }
      final document = _ShareDocument(items);
      final fileText = jsonEncode(document.toJson());
      final velaLink = 'vela://${base64Encode(utf8.encode(fileText))}';
      final contentItems = items
          .where((item) => item.kind == StreamSourceShareItemKind.content)
          .map((item) => item.content!)
          .toList(growable: false);
      String? kazumiLink;
      if (contentItems.length == 1) {
        kazumiLink =
            'kazumi://${base64Encode(utf8.encode(jsonEncode(contentItems.single)))}';
      } else if (contentItems.length > 1) {
        kazumiLink =
            'kazumi://${base64Encode(utf8.encode(jsonEncode(contentItems)))}';
      }
      return StreamSourceShareExportResult(
        status: excluded.isEmpty
            ? StreamSourceShareStatus.ok
            : StreamSourceShareStatus.partial,
        items: List<StreamSourceShareItem>.unmodifiable(items),
        excluded: List<StreamSourceShareExclusion>.unmodifiable(excluded),
        issues: const <StreamSourceShareIssueCode>[],
        fileText: fileText,
        payloadText: fileText,
        velaLink: velaLink,
        kazumiLink: kazumiLink,
      );
    } on _ShareCancelled {
      return const StreamSourceShareExportResult(
        status: StreamSourceShareStatus.cancelled,
        items: <StreamSourceShareItem>[],
        excluded: <StreamSourceShareExclusion>[],
        issues: <StreamSourceShareIssueCode>[
          StreamSourceShareIssueCode.cancelled,
        ],
      );
    }
  }

  void _addExportedItem({
    required StreamSourceShareItem item,
    required int index,
    required List<StreamSourceShareItem> items,
    required List<StreamSourceShareExclusion> excluded,
    required Map<String, List<({String version, String revision})>> seen,
  }) {
    final prior = seen[item.name];
    if (prior != null) {
      final exact = prior.any(
        (entry) => entry.version == item.version && entry.revision == item.revision,
      );
      final conflicting = prior.any(
        (entry) =>
            entry.version != item.version || entry.revision != item.revision,
      );
      final reasons = <StreamSourceShareIssueCode>[
        StreamSourceShareIssueCode.duplicate,
        if (conflicting && !exact) StreamSourceShareIssueCode.revisionDrift,
      ];
      excluded.add(
        StreamSourceShareExclusion(index: index, reasons: reasons),
      );
      return;
    }
    seen[item.name] = <({String version, String revision})>[
      (version: item.version, revision: item.revision),
    ];
    items.add(item);
  }
}

final class _ShareDocument {
  const _ShareDocument(this.items);

  final List<StreamSourceShareItem> items;

  Map<String, Object?> toJson() => <String, Object?>{
    'schema': 'vela.stream_source_share.v1',
    'items': items.map((item) => item.toJson()).toList(growable: false),
  };
}

final class StreamSourceShareReceiver {
  const StreamSourceShareReceiver({
    this.maxInputCharacters = 512 * 1024,
    this.maxDecodedBytes = 384 * 1024,
    this.maxItems = 64,
    this.maxContentBytes = 64 * 1024,
    this.maxDepth = 12,
    this.maxNodes = 2048,
  });

  final int maxInputCharacters;
  final int maxDecodedBytes;
  final int maxItems;
  final int maxContentBytes;
  final int maxDepth;
  final int maxNodes;

  StreamSourceSharePreviewResult preview(
    String input, {
    Iterable<StreamRuleDocument> existingRules = const <StreamRuleDocument>[],
    Map<String, String> existingRevisions = const <String, String>{},
    Set<String> approvedPublicReferences = const <String>{},
    Set<String> authorizedNames = const <String>{},
    StreamSourceShareCancellation? cancellation,
  }) {
    try {
      _checkCancellation(cancellation);
      if (input.length > maxInputCharacters) {
        return _previewFailure(
          StreamSourceShareInputKind.fileJson,
          StreamSourceSharePreviewStatus.rejected,
          const <StreamSourceShareIssueCode>[StreamSourceShareIssueCode.tooLarge],
        );
      }
      final trimmed = input.trim();
      if (trimmed.isEmpty) {
        return _previewFailure(
          StreamSourceShareInputKind.fileJson,
          StreamSourceSharePreviewStatus.rejected,
          const <StreamSourceShareIssueCode>[
            StreamSourceShareIssueCode.invalidInput,
          ],
        );
      }
      String decodedPayload = trimmed;
      var inputKind = StreamSourceShareInputKind.fileJson;
      final lower = trimmed.toLowerCase();
      if (lower.startsWith('kazumi://')) {
        inputKind = StreamSourceShareInputKind.kazumiLink;
        _checkCancellation(cancellation);
        final decoded = _decodeLinkPayload(
          trimmed.substring('kazumi://'.length),
        );
        if (decoded.error != null) {
          return _previewFailure(
            inputKind,
            StreamSourceSharePreviewStatus.rejected,
            <StreamSourceShareIssueCode>[decoded.error!],
          );
        }
        decodedPayload = decoded.text!;
      } else if (lower.startsWith('vela://')) {
        inputKind = StreamSourceShareInputKind.velaLink;
        _checkCancellation(cancellation);
        final decoded = _decodeLinkPayload(
          trimmed.substring('vela://'.length),
        );
        if (decoded.error != null) {
          return _previewFailure(
            inputKind,
            StreamSourceSharePreviewStatus.rejected,
            <StreamSourceShareIssueCode>[decoded.error!],
          );
        }
        decodedPayload = decoded.text!;
      }
      _checkCancellation(cancellation);
      if (_jsonDepthExceeds(decodedPayload, maxDepth)) {
        return _previewFailure(
          inputKind,
          StreamSourceSharePreviewStatus.rejected,
          const <StreamSourceShareIssueCode>[
            StreamSourceShareIssueCode.contentTooDeep,
          ],
        );
      }
      final Object? root;
      try {
        root = jsonDecode(decodedPayload);
      } catch (_) {
        return _previewFailure(
          inputKind,
          StreamSourceSharePreviewStatus.rejected,
          const <StreamSourceShareIssueCode>[
            StreamSourceShareIssueCode.invalidJson,
          ],
        );
      }
      final items = <StreamSourceSharePreviewItem>[];
      final excluded = <StreamSourceShareExclusion>[];
      final issues = <StreamSourceShareIssueCode>[];
      final seen = <String, ({String version, String revision})>{};
      final approved = approvedPublicReferences
          .map((reference) => reference.trim())
          .toSet();
      final existingList = existingRules.toList(growable: false);
      var itemIndex = 0;

      void addResult(int index, _ParsedItemResult result) {
        if (result.reasons.isNotEmpty) {
          excluded.add(
            StreamSourceShareExclusion(index: index, reasons: result.reasons),
          );
          return;
        }
        final item = result.item!;
        final prior = seen[item.name];
        if (prior != null) {
          final exact = prior.version == item.version &&
              prior.revision == item.revision;
          excluded.add(
            StreamSourceShareExclusion(
              index: index,
              reasons: <StreamSourceShareIssueCode>[
                StreamSourceShareIssueCode.duplicate,
                if (!exact) StreamSourceShareIssueCode.revisionDrift,
              ],
            ),
          );
          return;
        }
        seen[item.name] = (version: item.version, revision: item.revision);
        items.add(item.toPreviewItem());
      }

      if (root is Map) {
        final rootMap = _asStringMap(root);
        if (rootMap == null) {
          return _previewFailure(
            inputKind,
            StreamSourceSharePreviewStatus.rejected,
            const <StreamSourceShareIssueCode>[
              StreamSourceShareIssueCode.invalidInput,
            ],
          );
        }
        if (rootMap.containsKey('schema')) {
          if (rootMap['schema'] != 'vela.stream_source_share.v1') {
            return _previewFailure(
              inputKind,
              StreamSourceSharePreviewStatus.rejected,
              const <StreamSourceShareIssueCode>[
                StreamSourceShareIssueCode.invalidShareSchema,
              ],
            );
          }
          final topReasons = <StreamSourceShareIssueCode>{};
          for (final key in rootMap.keys) {
            if (key != 'schema' && key != 'items') {
              topReasons.addAll(_classifyKey(key));
              topReasons.add(StreamSourceShareIssueCode.unknownField);
            }
          }
          if (topReasons.isNotEmpty) {
            return _previewFailure(
              inputKind,
              StreamSourceSharePreviewStatus.rejected,
              topReasons.toList(growable: false),
            );
          }
          final rawItems = rootMap['items'];
          if (rawItems is! List) {
            return _previewFailure(
              inputKind,
              StreamSourceSharePreviewStatus.rejected,
              const <StreamSourceShareIssueCode>[
                StreamSourceShareIssueCode.invalidFieldType,
              ],
            );
          }
          if (rawItems.length > maxItems) {
            return _previewFailure(
              inputKind,
              StreamSourceSharePreviewStatus.rejected,
              const <StreamSourceShareIssueCode>[
                StreamSourceShareIssueCode.tooManyItems,
              ],
            );
          }
          for (final rawItem in rawItems) {
            _checkCancellation(cancellation);
            final map = _asStringMap(rawItem);
            if (map == null) {
              excluded.add(
                StreamSourceShareExclusion(
                  index: itemIndex,
                  reasons: const <StreamSourceShareIssueCode>[
                    StreamSourceShareIssueCode.invalidFieldType,
                  ],
                ),
              );
              itemIndex += 1;
              continue;
            }
            final result = _parseEnvelopeItem(
              map,
              approved: approved,
              authorizedNames: authorizedNames,
              existingRules: existingList,
              existingRevisions: existingRevisions,
              cancellation: cancellation,
            );
            addResult(itemIndex, result);
            itemIndex += 1;
          }
        } else {
          final result = _parsePlainRule(
            rootMap,
            authorizedNames: authorizedNames,
            existingRules: existingList,
            existingRevisions: existingRevisions,
            cancellation: cancellation,
          );
          addResult(0, result);
          itemIndex = 1;
        }
      } else if (root is List) {
        if (root.length > maxItems) {
          return _previewFailure(
            inputKind,
            StreamSourceSharePreviewStatus.rejected,
            const <StreamSourceShareIssueCode>[
              StreamSourceShareIssueCode.tooManyItems,
            ],
          );
        }
        for (final rawItem in root) {
          _checkCancellation(cancellation);
          final map = _asStringMap(rawItem);
          if (map == null) {
            excluded.add(
              StreamSourceShareExclusion(
                index: itemIndex,
                reasons: const <StreamSourceShareIssueCode>[
                  StreamSourceShareIssueCode.invalidFieldType,
                ],
              ),
            );
            itemIndex += 1;
            continue;
          }
          final result = _parsePlainRule(
            map,
            authorizedNames: authorizedNames,
            existingRules: existingList,
            existingRevisions: existingRevisions,
            cancellation: cancellation,
          );
          addResult(itemIndex, result);
          itemIndex += 1;
        }
      } else {
        return _previewFailure(
          inputKind,
          StreamSourceSharePreviewStatus.rejected,
          const <StreamSourceShareIssueCode>[
            StreamSourceShareIssueCode.invalidShareSchema,
          ],
        );
      }
      if (items.isEmpty && excluded.isEmpty) {
        return _previewFailure(
          inputKind,
          StreamSourceSharePreviewStatus.rejected,
          const <StreamSourceShareIssueCode>[
            StreamSourceShareIssueCode.invalidInput,
          ],
        );
      }
      final status = excluded.isEmpty
          ? StreamSourceSharePreviewStatus.ok
          : StreamSourceSharePreviewStatus.partial;
      return StreamSourceSharePreviewResult(
        status: status,
        inputKind: inputKind,
        items: List<StreamSourceSharePreviewItem>.unmodifiable(items),
        excluded: List<StreamSourceShareExclusion>.unmodifiable(excluded),
        issues: List<StreamSourceShareIssueCode>.unmodifiable(issues),
      );
    } on _ShareCancelled {
      return _previewFailure(
        StreamSourceShareInputKind.fileJson,
        StreamSourceSharePreviewStatus.cancelled,
        const <StreamSourceShareIssueCode>[
          StreamSourceShareIssueCode.cancelled,
        ],
      );
    }
  }

  _ParsedItemResult _parseEnvelopeItem(
    Map<String, Object?> raw, {
    required Set<String> approved,
    required Set<String> authorizedNames,
    required List<StreamRuleDocument> existingRules,
    required Map<String, String> existingRevisions,
    required StreamSourceShareCancellation? cancellation,
  }) {
    final reasons = <StreamSourceShareIssueCode>{};
    for (final key in raw.keys) {
      if (!_shareItemFields.contains(key)) {
        reasons.addAll(_classifyKey(key));
        reasons.add(StreamSourceShareIssueCode.unknownField);
      }
    }
    if (reasons.isNotEmpty) {
      return _ParsedItemResult(reasons: reasons.toList(growable: false));
    }
    final name = raw['name'];
    final version = raw['version'];
    final useNativePlayer = raw['useNativePlayer'];
    final antiCrawlerEnabled = raw['antiCrawlerEnabled'];
    final author = raw['author'];
    final lastUpdate = raw['lastUpdate'];
    if (name is! String ||
        version is! String ||
        useNativePlayer is! bool ||
        antiCrawlerEnabled is! bool ||
        author is! String ||
        lastUpdate is! String) {
      return const _ParsedItemResult(
        reasons: <StreamSourceShareIssueCode>[
          StreamSourceShareIssueCode.invalidFieldType,
        ],
      );
    }
    _validateMetadataString(
      name,
      reasons,
      maxLength: 128,
      allowEmpty: false,
      nameField: true,
    );
    _validateMetadataString(
      version,
      reasons,
      maxLength: 64,
      allowEmpty: false,
    );
    _validateMetadataString(
      author,
      reasons,
      maxLength: 128,
      allowEmpty: false,
    );
    _validateMetadataString(
      lastUpdate,
      reasons,
      maxLength: 64,
      allowEmpty: true,
    );
    bool? enabled;
    if (raw.containsKey('enabled')) {
      final rawEnabled = raw['enabled'];
      if (rawEnabled is! bool) {
        reasons.add(StreamSourceShareIssueCode.invalidFieldType);
      } else {
        enabled = rawEnabled;
      }
    }
    final hasReference = raw.containsKey('reference');
    final hasContent = raw.containsKey('content');
    if (hasReference == hasContent) {
      reasons.add(StreamSourceShareIssueCode.invalidInput);
      return _ParsedItemResult(reasons: reasons.toList(growable: false));
    }
    if (hasReference && raw.containsKey('license')) {
      reasons.add(StreamSourceShareIssueCode.invalidInput);
    }
    if (reasons.isNotEmpty) {
      return _ParsedItemResult(reasons: reasons.toList(growable: false));
    }
    final warnings = <StreamSourceShareIssueCode>{};
    final providedRevision = raw['revision'];
    if (raw.containsKey('revision') && providedRevision is! String) {
      return const _ParsedItemResult(
        reasons: <StreamSourceShareIssueCode>[
          StreamSourceShareIssueCode.invalidFieldType,
        ],
      );
    }
    if (hasReference) {
      final rawReference = raw['reference'];
      if (rawReference is! String) {
        return const _ParsedItemResult(
          reasons: <StreamSourceShareIssueCode>[
            StreamSourceShareIssueCode.invalidFieldType,
          ],
        );
      }
      String? safeReference;
      final referenceReasons = _validateReference(rawReference, name);
      if (referenceReasons.isNotEmpty || !approved.contains(rawReference.trim())) {
        warnings.add(StreamSourceShareIssueCode.referenceInvalid);
      } else {
        safeReference = rawReference.trim();
      }
      final revision = _revisionForItemValues(
        name: name,
        version: version,
        useNativePlayer: useNativePlayer,
        antiCrawlerEnabled: antiCrawlerEnabled,
        author: author,
        lastUpdate: lastUpdate,
        reference: rawReference,
      );
      if (providedRevision is String &&
          providedRevision.isNotEmpty &&
          providedRevision != revision) {
        warnings.add(StreamSourceShareIssueCode.revisionDrift);
      }
      if (existingRevisions[name] != null &&
          existingRevisions[name] != revision) {
        warnings.add(StreamSourceShareIssueCode.revisionDrift);
      }
      for (final existing in existingRules) {
        if (existing.name == name &&
            existing.declaredVersion != null &&
            existing.declaredVersion != version) {
          warnings.add(StreamSourceShareIssueCode.revisionDrift);
        }
      }
      if (safeReference == null || !authorizedNames.contains(name)) {
        warnings.add(StreamSourceShareIssueCode.requiresReauthorization);
      }
      return _ParsedItemResult(
        item: _ParsedShareItem(
          name: name,
          version: version,
          useNativePlayer: useNativePlayer,
          antiCrawlerEnabled: antiCrawlerEnabled,
          author: author,
          lastUpdate: lastUpdate,
          kind: StreamSourceShareItemKind.reference,
          revision: revision,
          warnings: warnings,
          enabled: enabled,
          reference: safeReference,
        ),
      );
    }
    Map<String, Object?>? license;
    if (raw.containsKey('license')) {
      final rawLicense = _asStringMap(raw['license']);
      if (rawLicense == null) {
        return const _ParsedItemResult(
          reasons: <StreamSourceShareIssueCode>[
            StreamSourceShareIssueCode.invalidFieldType,
          ],
        );
      }
      final licenseReasons = <StreamSourceShareIssueCode>{};
      for (final key in rawLicense.keys) {
        if (!_licenseFields.contains(key)) {
          licenseReasons.addAll(_classifyKey(key));
          licenseReasons.add(StreamSourceShareIssueCode.unknownField);
        }
      }
      final rawLicenseName = rawLicense['name'];
      final rawLicenseNotice = rawLicense['notice'];
      if (rawLicenseName is! String ||
          (rawLicenseNotice != null && rawLicenseNotice is! String)) {
        licenseReasons.add(StreamSourceShareIssueCode.invalidFieldType);
      } else {
        _validateMetadataString(
          rawLicenseName,
          licenseReasons,
          maxLength: 64,
          allowEmpty: false,
        );
        if (rawLicenseNotice is String && rawLicenseNotice.isNotEmpty) {
          _validateMetadataString(
            rawLicenseNotice,
            licenseReasons,
            maxLength: 512,
            allowEmpty: true,
          );
        }
      }
      if (licenseReasons.isNotEmpty) {
        return _ParsedItemResult(
          reasons: licenseReasons.toList(growable: false),
        );
      }
      license = rawLicense;
    }
    final rawContent = raw['content'];
    final sanitized = _sanitizeRuleContent(
      rawContent,
      expectedName: name,
      expectedVersion: version,
      maxDepth: maxDepth,
      maxNodes: maxNodes,
      maxContentBytes: maxContentBytes,
      cancellation: cancellation,
    );
    if (sanitized.reasons.isNotEmpty) {
      return _ParsedItemResult(reasons: sanitized.reasons);
    }
    final content = <String, Object?>{
      ...sanitized.content!,
      'name': name,
      'version': version,
      'useNativePlayer': useNativePlayer,
      'antiCrawlerEnabled': antiCrawlerEnabled,
      'author': author,
      'lastUpdate': lastUpdate,
    };
    final imported = const StreamRuleImporter().importPayload(content);
    final importedEntry =
        imported.entries.length == 1 ? imported.entries.single : null;
    if (importedEntry == null ||
        importedEntry.disposition != StreamRuleImportDisposition.added ||
        importedEntry.compiled == null ||
        importedEntry.rule == null) {
      return const _ParsedItemResult(
        reasons: <StreamSourceShareIssueCode>[
          StreamSourceShareIssueCode.invalidRule,
        ],
      );
    }
    final licenseName = license?['name'] as String?;
    final licenseNoticeRaw = license?['notice'];
    final licenseNotice =
        licenseNoticeRaw is String && licenseNoticeRaw.isNotEmpty
            ? licenseNoticeRaw
            : null;
    final revision = _revisionForItemValues(
      name: name,
      version: version,
      useNativePlayer: useNativePlayer,
      antiCrawlerEnabled: antiCrawlerEnabled,
      author: author,
      lastUpdate: lastUpdate,
      licenseName: licenseName,
      licenseNotice: licenseNotice,
      content: content,
    );
    if (providedRevision is String &&
        providedRevision.isNotEmpty &&
        providedRevision != revision) {
      warnings.add(StreamSourceShareIssueCode.revisionDrift);
    }
    if (existingRevisions[name] != null && existingRevisions[name] != revision) {
      warnings.add(StreamSourceShareIssueCode.revisionDrift);
    }
    for (final existing in existingRules) {
      if (existing.name != name) continue;
      if (existing.version != importedEntry.rule!.version) {
        warnings.add(StreamSourceShareIssueCode.revisionDrift);
      }
      if (existing.declaredVersion != null &&
          existing.declaredVersion != version) {
        warnings.add(StreamSourceShareIssueCode.revisionDrift);
      }
    }
    if (licenseName == null ||
        licenseName.isEmpty ||
        author.isEmpty ||
        !authorizedNames.contains(name)) {
      if (licenseName == null || licenseName.isEmpty || author.isEmpty) {
        warnings.add(StreamSourceShareIssueCode.missingLicenseAttribution);
      }
      warnings.add(StreamSourceShareIssueCode.requiresReauthorization);
    }
    return _ParsedItemResult(
      item: _ParsedShareItem(
        name: name,
        version: version,
        useNativePlayer: useNativePlayer,
        antiCrawlerEnabled: antiCrawlerEnabled,
        author: author,
        lastUpdate: lastUpdate,
        kind: StreamSourceShareItemKind.content,
        revision: revision,
        warnings: warnings,
        enabled: enabled,
        licenseName: licenseName,
        licenseNotice: licenseNotice,
        content: content,
      ),
    );
  }

  _ParsedItemResult _parsePlainRule(
    Map<String, Object?> raw, {
    required Set<String> authorizedNames,
    required List<StreamRuleDocument> existingRules,
    required Map<String, String> existingRevisions,
    required StreamSourceShareCancellation? cancellation,
  }) {
    _checkCancellation(cancellation);
    final rawName = raw['name'];
    if (rawName is! String || rawName.trim().isEmpty) {
      return const _ParsedItemResult(
        reasons: <StreamSourceShareIssueCode>[
          StreamSourceShareIssueCode.invalidRule,
        ],
      );
    }
    final name = rawName.trim();
    final rawVersion = raw['version'];
    final version = rawVersion is String && rawVersion.trim().isNotEmpty
        ? rawVersion.trim()
        : rawVersion is num
        ? rawVersion.toString()
        : '1';
    final useNativePlayer = raw['useNativePlayer'] == true;
    final antiCrawlerEnabled = raw['antiCrawlerEnabled'] == true;
    final rawAuthor = raw['author'];
    final rawLastUpdate = raw['lastUpdate'];
    final author = rawAuthor is String ? rawAuthor.trim() : '';
    final lastUpdate = rawLastUpdate is String ? rawLastUpdate.trim() : '';
    final metadataReasons = <StreamSourceShareIssueCode>{};
    _validateMetadataString(
      name,
      metadataReasons,
      maxLength: 128,
      allowEmpty: false,
      nameField: true,
    );
    _validateMetadataString(
      version,
      metadataReasons,
      maxLength: 64,
      allowEmpty: false,
    );
    if (author.isNotEmpty) {
      _validateMetadataString(
        author,
        metadataReasons,
        maxLength: 128,
        allowEmpty: true,
      );
    }
    if (lastUpdate.isNotEmpty) {
      _validateMetadataString(
        lastUpdate,
        metadataReasons,
        maxLength: 64,
        allowEmpty: true,
      );
    }
    if (metadataReasons.isNotEmpty) {
      return _ParsedItemResult(
        reasons: metadataReasons.toList(growable: false),
      );
    }
    final sanitized = _sanitizeRuleContent(
      raw,
      expectedName: name,
      expectedVersion: version,
      maxDepth: maxDepth,
      maxNodes: maxNodes,
      maxContentBytes: maxContentBytes,
      cancellation: cancellation,
    );
    if (sanitized.reasons.isNotEmpty) {
      return _ParsedItemResult(reasons: sanitized.reasons);
    }
    final content = <String, Object?>{
      ...sanitized.content!,
      'name': name,
      'version': version,
      'useNativePlayer': useNativePlayer,
      'antiCrawlerEnabled': antiCrawlerEnabled,
      if (author.isNotEmpty) 'author': author,
      if (lastUpdate.isNotEmpty) 'lastUpdate': lastUpdate,
    };
    final imported = const StreamRuleImporter().importPayload(content);
    final importedEntry =
        imported.entries.length == 1 ? imported.entries.single : null;
    if (importedEntry == null ||
        importedEntry.disposition != StreamRuleImportDisposition.added ||
        importedEntry.compiled == null ||
        importedEntry.rule == null) {
      return const _ParsedItemResult(
        reasons: <StreamSourceShareIssueCode>[
          StreamSourceShareIssueCode.invalidRule,
        ],
      );
    }
    final revision = _revisionForItemValues(
      name: name,
      version: version,
      useNativePlayer: useNativePlayer,
      antiCrawlerEnabled: antiCrawlerEnabled,
      author: author,
      lastUpdate: lastUpdate,
      content: content,
    );
    final warnings = <StreamSourceShareIssueCode>{
      StreamSourceShareIssueCode.missingLicenseAttribution,
      StreamSourceShareIssueCode.requiresReauthorization,
    };
    if (existingRevisions[name] != null && existingRevisions[name] != revision) {
      warnings.add(StreamSourceShareIssueCode.revisionDrift);
    }
    for (final existing in existingRules) {
      if (existing.name != name) continue;
      if (existing.version != importedEntry.rule!.version) {
        warnings.add(StreamSourceShareIssueCode.revisionDrift);
      }
      if (existing.declaredVersion != null &&
          existing.declaredVersion != version) {
        warnings.add(StreamSourceShareIssueCode.revisionDrift);
      }
    }
    return _ParsedItemResult(
      item: _ParsedShareItem(
        name: name,
        version: version,
        useNativePlayer: useNativePlayer,
        antiCrawlerEnabled: antiCrawlerEnabled,
        author: author,
        lastUpdate: lastUpdate,
        kind: StreamSourceShareItemKind.content,
        revision: revision,
        warnings: warnings,
        content: content,
      ),
    );
  }

  StreamSourceSharePreviewResult _previewFailure(
    StreamSourceShareInputKind inputKind,
    StreamSourceSharePreviewStatus status,
    List<StreamSourceShareIssueCode> issues,
  ) => StreamSourceSharePreviewResult(
    status: status,
    inputKind: inputKind,
    items: const <StreamSourceSharePreviewItem>[],
    excluded: const <StreamSourceShareExclusion>[],
    issues: List<StreamSourceShareIssueCode>.unmodifiable(issues),
  );

  ({String? text, StreamSourceShareIssueCode? error}) _decodeLinkPayload(
    String payload,
  ) {
    final trimmed = payload.trim();
    if (trimmed.isEmpty ||
        trimmed.length > maxDecodedBytes * 2 ||
        RegExp(r'\s').hasMatch(trimmed) ||
        !RegExp(r'^[A-Za-z0-9+/]*={0,2}$').hasMatch(trimmed) ||
        trimmed.length % 4 != 0) {
      return (text: null, error: StreamSourceShareIssueCode.invalidEncoding);
    }
    final List<int> bytes;
    try {
      bytes = base64Decode(trimmed);
    } catch (_) {
      return (text: null, error: StreamSourceShareIssueCode.invalidEncoding);
    }
    if (bytes.length > maxDecodedBytes) {
      return (text: null, error: StreamSourceShareIssueCode.tooLarge);
    }
    try {
      return (text: utf8.decode(bytes), error: null);
    } catch (_) {
      return (text: null, error: StreamSourceShareIssueCode.invalidEncoding);
    }
  }
}

Map<String, Object?>? _asStringMap(Object? value) {
  if (value is! Map) return null;
  final result = <String, Object?>{};
  for (final entry in value.entries) {
    final key = entry.key;
    if (key is! String) return null;
    result[key] = entry.value;
  }
  return result;
}

bool _jsonDepthExceeds(String text, int maxDepth) {
  var depth = 0;
  var inString = false;
  var escaped = false;
  for (final code in text.codeUnits) {
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (code == 0x5c) {
        escaped = true;
      } else if (code == 0x22) {
        inString = false;
      }
      continue;
    }
    if (code == 0x22) {
      inString = true;
    } else if (code == 0x7b || code == 0x5b) {
      depth += 1;
      if (depth > maxDepth) return true;
    } else if (code == 0x7d || code == 0x5d) {
      depth -= 1;
      if (depth < 0) return false;
    }
  }
  return false;
}
