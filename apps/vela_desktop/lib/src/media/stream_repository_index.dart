import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../quality/network_acceleration_policy.dart';
import '../quality/network_settings.dart';
import 'remote/auth/stream_transport.dart';
import 'stream_rule_adapter.dart';
import 'stream_rule_import.dart';

enum StreamRepositoryPayloadKind { ruleIndex, singleRule, ruleBatch, webPage, unknown }

enum StreamRepositoryRuleStatus {
  pendingConfirmation('待确认'),
  confirmed('已确认'),
  disabledUnknownCapability('未知能力已禁用'),
  disabledUnsupportedCapability('不支持能力已禁用'),
  versionMismatch('版本不匹配'),
  rejected('已拒绝'),
  failed('下载失败'),
  notFetched('未获取');

  const StreamRepositoryRuleStatus(this.label);
  final String label;
}

final class StreamRepositoryException implements Exception {
  const StreamRepositoryException(
    this.code, [
    this.message = '',
    this.statusCode,
  ]);

  final int? statusCode;
  bool get isNetworkFailure => const {
    'timeout',
    'tlsError',
    'unreachable',
    'proxyUnavailable',
  }.contains(code);

  final String code;
  final String message;

  @override
  String toString() => 'StreamRepositoryException($code)';
}

final class StreamRepositoryLocation {
  const StreamRepositoryLocation._({
    required this.directoryUri,
    required this.indexUri,
    required this.host,
    required this.origin,
  });

  factory StreamRepositoryLocation.isolatedLoopbackForTesting(
    Uri directoryUri,
  ) {
    if (directoryUri.scheme.toLowerCase() != 'http' ||
        !directoryUri.hasPort ||
        directoryUri.port <= 0 ||
        directoryUri.port > 65535 ||
        directoryUri.userInfo.isNotEmpty ||
        directoryUri.hasQuery ||
        directoryUri.hasFragment) {
      throw const StreamRepositoryException(
        'invalidRepositoryUrl',
        '隔离回环仓库地址无效',
      );
    }
    final host = directoryUri.host.toLowerCase();
    if (host != '127.0.0.1' && host != '::1') {
      throw const StreamRepositoryException(
        'invalidRepositoryUrl',
        '隔离回环仅允许本机回环地址',
      );
    }
    final rawPath = directoryUri.path.isEmpty ? '/' : directoryUri.path;
    if (rawPath.contains('\\') ||
        RegExp(r'%2f|%5c|%00', caseSensitive: false).hasMatch(rawPath)) {
      throw const StreamRepositoryException('pathNotAllowed', '仓库路径不安全');
    }
    final parts = rawPath.split('/');
    final segments = <String>[];
    for (var i = 1; i < parts.length; i++) {
      final part = parts[i];
      if (part.isEmpty) {
        if (i == parts.length - 1) continue;
        throw const StreamRepositoryException('pathNotAllowed', '仓库路径不安全');
      }
      final decoded = Uri.decodeComponent(part);
      if (decoded.isEmpty ||
          decoded == '.' ||
          decoded == '..' ||
          decoded.contains('/') ||
          decoded.contains('\\') ||
          RegExp(r'[\x00-\x1f\x7f]').hasMatch(decoded)) {
        throw const StreamRepositoryException('pathNotAllowed', '仓库路径不安全');
      }
      segments.add(part);
    }
    final isFile =
        !rawPath.endsWith('/') &&
        segments.isNotEmpty &&
        Uri.decodeComponent(segments.last).toLowerCase().endsWith('.json');
    if (isFile) segments.removeLast();
    final directoryPath =
        segments.isEmpty ? '/' : '/${segments.join('/')}/';
    final authority =
        host.contains(':') ? '[$host]:${directoryUri.port}' : '$host:${directoryUri.port}';
    final directory = Uri.parse('http://$authority$directoryPath');
    return StreamRepositoryLocation._(
      directoryUri: directory,
      indexUri: isFile ? directoryUri : directory.resolve('index.json'),
      host: directory.host.toLowerCase(),
      origin: directory.origin,
    );
  }

  final Uri directoryUri;
  final Uri indexUri;
  final String host;
  final String origin;

  // Preserve existing directory identities, but distinguish sibling JSON files.
  String get upstreamId => indexUri == directoryUri.resolve('index.json')
      ? directoryUri.toString()
      : indexUri.toString();

  static StreamRepositoryLocation parse(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty ||
        trimmed.length > 2048 ||
        RegExp(r'[\x00-\x1f\x7f\s]').hasMatch(trimmed)) {
      throw const StreamRepositoryException('invalidRepositoryUrl', '仓库地址无效');
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null || uri.host.isEmpty) {
      throw const StreamRepositoryException('invalidRepositoryUrl', '仓库地址无效');
    }
    if (uri.scheme.toLowerCase() != 'https') {
      throw const StreamRepositoryException('schemeNotAllowed', '仅支持 HTTPS 仓库地址');
    }
    if (uri.userInfo.isNotEmpty) {
      throw const StreamRepositoryException('credentialsNotAllowed', '仓库地址不允许包含凭据');
    }
    if (uri.hasQuery) {
      throw const StreamRepositoryException('queryNotAllowed', '仓库地址不允许包含查询参数');
    }
    if (uri.hasFragment) {
      throw const StreamRepositoryException('fragmentNotAllowed', '仓库地址不允许包含片段');
    }
    if (uri.hasPort && uri.port != 443) {
      throw const StreamRepositoryException('portNotAllowed', '仓库地址仅支持 443 端口');
    }

    final host = uri.host.toLowerCase();
    if (!RegExp(r'^[a-z0-9-]+(?:\.[a-z0-9-]+)+$').hasMatch(host) ||
        host.endsWith('.localhost') ||
        host.endsWith('.local') ||
        RegExp(r'^(?:0x[0-9a-f]+|[0-9]+)(?:\.(?:0x[0-9a-f]+|[0-9]+))*$')
            .hasMatch(host)) {
      throw const StreamRepositoryException(
        'blockedAddress',
        '请使用公网 HTTPS 域名，不能使用本机、内网或数字地址。',
      );
    }
    final rawPath = _rawUrlPath(trimmed);
    if (rawPath.isEmpty) {
      throw const StreamRepositoryException('invalidRepositoryUrl', '仓库地址无效');
    }
    if (rawPath.contains('\\') ||
        RegExp(r'%2f|%5c|%00', caseSensitive: false).hasMatch(rawPath)) {
      throw const StreamRepositoryException('pathNotAllowed', '仓库路径不安全');
    }
    final parts = rawPath.split('/');
    final segments = <String>[];
    for (var i = 1; i < parts.length; i++) {
      final part = parts[i];
      if (part.isEmpty) {
        if (i == parts.length - 1) continue;
        throw const StreamRepositoryException('pathNotAllowed', '仓库路径不安全');
      }
      final String decoded;
      try {
        decoded = Uri.decodeComponent(part);
      } catch (_) {
        throw const StreamRepositoryException('pathNotAllowed', '仓库路径不安全');
      }
      if (decoded == '.' ||
          decoded == '..' ||
          decoded.contains('/') ||
          decoded.contains('\\') ||
          RegExp(r'[\x00-\x1f\x7f]').hasMatch(decoded)) {
        throw const StreamRepositoryException('pathNotAllowed', '仓库路径不安全');
      }
      segments.add(part);
    }
    final isFile =
        !rawPath.endsWith('/') &&
        segments.isNotEmpty &&
        Uri.decodeComponent(segments.last).toLowerCase().endsWith('.json');
    if (isFile) segments.removeLast();
    final directoryPath =
        segments.isEmpty ? '/' : '/${segments.join('/')}/';
    final authority = uri.hasPort
        ? '${uri.host.toLowerCase()}:${uri.port}'
        : uri.host.toLowerCase();
    final directoryUri = Uri.parse('https://$authority$directoryPath');
    return StreamRepositoryLocation._(
      directoryUri: directoryUri,
      indexUri: isFile ? uri : directoryUri.resolve('index.json'),
      host: directoryUri.host.toLowerCase(),
      origin: directoryUri.origin,
    );
  }

  static String _rawUrlPath(String raw) {
    final scheme = raw.indexOf('://');
    if (scheme < 0) return '';
    final authorityStart = scheme + 3;
    var end = raw.length;
    final query = raw.indexOf('?', authorityStart);
    if (query >= 0 && query < end) end = query;
    final fragment = raw.indexOf('#', authorityStart);
    if (fragment >= 0 && fragment < end) end = fragment;
    final slash = raw.indexOf('/', authorityStart);
    if (slash < 0 || slash >= end) return '/';
    return raw.substring(slash, end);
  }

  static bool isSafeRuleName(String name) {
    if (name.isEmpty ||
        name.length > 128 ||
        name.trim() != name ||
        name.startsWith('.') ||
        name.contains('..')) {
      return false;
    }
    return !RegExp(r'[\x00-\x1f\x7f\\/:*?"<>|%#]').hasMatch(name);
  }

  Uri ruleUriFor(String name) {
    if (!isSafeRuleName(name)) {
      throw const StreamRepositoryException('unsafeRuleName', '规则名称不安全');
    }
    final baseSegments = directoryUri.pathSegments
        .where((segment) => segment.isNotEmpty)
        .toList(growable: false);
    final uri = directoryUri.replace(
      pathSegments: <String>[...baseSegments, '$name.json'],
      query: null,
      fragment: null,
    );
    if (!_isInsideDirectory(uri)) {
      throw const StreamRepositoryException('unsafeRuleName', '规则地址越过仓库目录');
    }
    return uri;
  }

  bool _isInsideDirectory(Uri uri) {
    if (uri.scheme != directoryUri.scheme ||
        uri.host.toLowerCase() != host ||
        uri.port != directoryUri.port ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      return false;
    }
    final directorySegments = directoryUri.pathSegments
        .where((segment) => segment.isNotEmpty)
        .toList(growable: false);
    final segments = uri.pathSegments;
    if (segments.length != directorySegments.length + 1) return false;
    for (var i = 0; i < directorySegments.length; i++) {
      if (segments[i] != directorySegments[i]) return false;
    }
    return segments.last.isNotEmpty;
  }

  static bool isSameExactUri(Uri expected, Uri actual) {
    final expectedScheme = expected.scheme.toLowerCase();
    if (expectedScheme != 'https' &&
        !(expectedScheme == 'http' && _isLoopbackHost(expected.host))) {
      return false;
    }
    if (actual.scheme.toLowerCase() != expectedScheme ||
        actual.userInfo.isNotEmpty ||
        actual.hasQuery ||
        actual.hasFragment) {
      return false;
    }
    if (actual.scheme != expected.scheme ||
        actual.host.toLowerCase() != expected.host.toLowerCase() ||
        actual.port != expected.port) {
      return false;
    }
    final left = actual.pathSegments;
    final right = expected.pathSegments;
    if (left.length != right.length) return false;
    for (var i = 0; i < left.length; i++) {
      if (left[i] != right[i]) return false;
    }
    return true;
  }

  static bool _isLoopbackHost(String host) {
    final lower = host.toLowerCase();
    return lower == '127.0.0.1' || lower == '::1';
  }
}

abstract final class StreamRepositoryPayloadClassifier {
  static final RegExp _htmlStart = RegExp(
    r'^\s*(?:<!doctype\s+html\b|<html\b|<head\b|<body\b|<script\b)',
    caseSensitive: false,
  );

  static StreamRepositoryPayloadKind classifyBytes(
    List<int> bytes, {
    String? contentType,
  }) =>
      classifyText(
        utf8.decode(bytes, allowMalformed: true),
        contentType: contentType,
      );

  static StreamRepositoryPayloadKind classifyText(
    String text, {
    String? contentType,
  }) {
    if (contentType != null &&
        contentType.toLowerCase().contains('text/html')) {
      return StreamRepositoryPayloadKind.webPage;
    }
    final trimmed = (text.startsWith('\uFEFF') ? text.substring(1) : text)
        .trimLeft();
    if (_htmlStart.hasMatch(trimmed)) {
      return StreamRepositoryPayloadKind.webPage;
    }
    if (trimmed.isEmpty) return StreamRepositoryPayloadKind.unknown;
    final Object? decoded;
    try {
      decoded = jsonDecode(trimmed);
    } catch (_) {
      return StreamRepositoryPayloadKind.unknown;
    }
    return _classifyDecoded(decoded);
  }

  static StreamRepositoryPayloadKind _classifyDecoded(Object? decoded) {
    if (decoded is List) {
      if (decoded.isEmpty) return StreamRepositoryPayloadKind.ruleIndex;
      var allMaps = true;
      var anyRule = false;
      var allRule = true;
      var allIndexEntries = true;
      for (final item in decoded) {
        if (item is! Map) {
          allMaps = false;
          break;
        }
        final rule = _looksLikeRule(item);
        if (rule) {
          anyRule = true;
        } else {
          allRule = false;
        }
        if (!item.containsKey('name') || !item.containsKey('version')) {
          allIndexEntries = false;
        }
      }
      if (!allMaps) return StreamRepositoryPayloadKind.unknown;
      if (anyRule) {
        return allRule
            ? StreamRepositoryPayloadKind.ruleBatch
            : StreamRepositoryPayloadKind.unknown;
      }
      return allIndexEntries
          ? StreamRepositoryPayloadKind.ruleIndex
          : StreamRepositoryPayloadKind.unknown;
    }
    if (decoded is Map) {
      if (_looksLikeRule(decoded)) {
        return StreamRepositoryPayloadKind.singleRule;
      }
      if (decoded.containsKey('collections')) {
        return StreamRepositoryPayloadKind.ruleIndex;
      }
      if (decoded['rules'] is List ||
          decoded['items'] is List ||
          decoded['entries'] is List) {
        return StreamRepositoryPayloadKind.ruleIndex;
      }
      return StreamRepositoryPayloadKind.unknown;
    }
    return StreamRepositoryPayloadKind.unknown;
  }

  static bool _looksLikeRule(Map<dynamic, dynamic> map) {
    const keys = <String>{
      'searchURL',
      'searchApiConfig',
      'chapterApiConfig',
      'chapterRoads',
      'chapterResult',
      'searchList',
      'searchName',
      'searchResult',
      'baseURL',
      'baseUrl',
      'search',
      'detail',
      'chapter',
      'play',
    };
    final normalized = keys.map((k) => k.toLowerCase()).toSet();
    return map.keys.whereType<String>().any(
      (k) => normalized.contains(k.toLowerCase().replaceAll('_', '')),
    );
  }
}

final class StreamRepositoryEntry {
  const StreamRepositoryEntry({
    required this.collection,
    required this.sourceOrder,
    required this.name,
    required this.version,
    required this.useNativePlayer,
    required this.antiCrawlerEnabled,
    required this.requiredCapabilities,
    required this.extra,
    this.author,
    this.lastUpdate,
  });

  final String collection;
  final int sourceOrder;
  final String name;
  final String version;
  final bool useNativePlayer;
  final bool antiCrawlerEnabled;
  final String? author;
  final String? lastUpdate;
  final List<String> requiredCapabilities;
  final Map<String, Object?> extra;

  String get key => '$collection/$name';

  Map<String, Object?> toJson() => <String, Object?>{
        'collection': collection,
        'sourceOrder': sourceOrder,
        'name': name,
        'version': version,
        'useNativePlayer': useNativePlayer,
        'antiCrawlerEnabled': antiCrawlerEnabled,
        if (author != null) 'author': author,
        if (lastUpdate != null) 'lastUpdate': lastUpdate,
        'requiredCapabilities': requiredCapabilities,
        'extra': extra,
      };

  @override
  String toString() => 'StreamRepositoryEntry($key, $version)';
}

final class StreamRepositoryRejectedEntry {
  const StreamRepositoryRejectedEntry({
    required this.collection,
    required this.sourceOrder,
    required this.code,
    required this.message,
    this.name,
  });

  final String collection;
  final int sourceOrder;
  final String? name;
  final String code;
  final String message;

  Map<String, Object?> toJson() => <String, Object?>{
        'collection': collection,
        'sourceOrder': sourceOrder,
        if (name != null) 'name': name,
        'code': code,
        'message': message,
      };

  @override
  String toString() => 'StreamRepositoryRejectedEntry($code)';
}

final class StreamRepositoryCollection {
  const StreamRepositoryCollection({
    required this.name,
    required this.entries,
  });

  final String name;
  final List<StreamRepositoryEntry> entries;

  Map<String, Object?> toJson() => <String, Object?>{
        'name': name,
        'entries': entries.map((entry) => entry.toJson()).toList(),
      };
}

final class StreamRepositoryIndex {
  const StreamRepositoryIndex({
    required this.collections,
    required this.entries,
    required this.rejectedEntries,
  });

  final List<StreamRepositoryCollection> collections;
  final List<StreamRepositoryEntry> entries;
  final List<StreamRepositoryRejectedEntry> rejectedEntries;
}

final class StreamRepositoryIndexParser {
  const StreamRepositoryIndexParser();

  StreamRepositoryIndex parseJson(String jsonText, {int maxEntries = 200}) {
    final kind = StreamRepositoryPayloadClassifier.classifyText(jsonText);
    if (kind == StreamRepositoryPayloadKind.webPage) {
      throw const StreamRepositoryException('webPageDetected', '检测到网页内容，已拒绝作为索引');
    }
    if (kind != StreamRepositoryPayloadKind.ruleIndex) {
      throw const StreamRepositoryException('notIndex', '响应不是规则索引');
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(jsonText);
    } catch (_) {
      throw const StreamRepositoryException('invalidJson', '索引 JSON 无效');
    }
    return _parseDecoded(decoded, maxEntries);
  }

  StreamRepositoryIndex _parseDecoded(Object? decoded, int maxEntries) {
    if (maxEntries <= 0) throw ArgumentError.value(maxEntries, 'maxEntries');
    final rawCollections = _extractCollections(decoded);
    var rawCount = 0;
    for (final collection in rawCollections) {
      rawCount += collection.items.length;
    }
    if (rawCount > maxEntries) {
      throw const StreamRepositoryException('tooManyEntries', '索引条目数量超过限制');
    }
    final collections = <StreamRepositoryCollection>[];
    final allEntries = <StreamRepositoryEntry>[];
    final rejected = <StreamRepositoryRejectedEntry>[];
    for (final rawCollection in rawCollections) {
      final entries = <StreamRepositoryEntry>[];
      final seenNames = <String>{};
      for (var i = 0; i < rawCollection.items.length; i++) {
        final raw = rawCollection.items[i];
        String? rejectedName;
        if (raw is Map && raw['name'] is String) {
          final candidate = raw['name'] as String;
          if (StreamRepositoryLocation.isSafeRuleName(candidate)) {
            rejectedName = candidate;
          }
        }
        try {
          final entry = _parseEntry(
            raw,
            collection: rawCollection.name,
            sourceOrder: i,
          );
          if (!seenNames.add(entry.name)) {
            throw const _InvalidRepositoryEntry(
              'duplicateEntry',
              '同一集合存在重复规则条目',
            );
          }
          entries.add(entry);
          allEntries.add(entry);
        } on _InvalidRepositoryEntry catch (error) {
          rejected.add(
            StreamRepositoryRejectedEntry(
              collection: rawCollection.name,
              sourceOrder: i,
              name: rejectedName,
              code: error.code,
              message: error.message,
            ),
          );
        }
      }
      collections.add(
        StreamRepositoryCollection(
          name: rawCollection.name,
          entries: List.unmodifiable(entries),
        ),
      );
    }
    return StreamRepositoryIndex(
      collections: List.unmodifiable(collections),
      entries: List.unmodifiable(allEntries),
      rejectedEntries: List.unmodifiable(rejected),
    );
  }

  List<_RawRepositoryCollection> _extractCollections(Object? decoded) {
    if (decoded is List) {
      return <_RawRepositoryCollection>[
        _RawRepositoryCollection('default', decoded),
      ];
    }
    if (decoded is! Map) {
      throw const StreamRepositoryException('invalidIndex', '索引结构无效');
    }
    for (final key in decoded.keys) {
      if (key is! String ||
          StreamRuleSafety.isSensitiveKey(key) ||
          StreamRuleSafety.isDangerousKey(key)) {
        throw const StreamRepositoryException('invalidIndex', '索引包含受限字段');
      }
    }
    final collectionsValue = decoded['collections'];
    if (collectionsValue is Map) {
      final result = <_RawRepositoryCollection>[];
      final seen = <String>{};
      for (final entry in collectionsValue.entries) {
        final name = entry.key;
        if (name is! String || !_isSafeCollectionName(name)) {
          throw const StreamRepositoryException('invalidCollection', '索引集合名称无效');
        }
        if (!seen.add(name)) {
          throw const StreamRepositoryException('invalidCollection', '索引集合名称重复');
        }
        if (entry.value is! List) {
          throw const StreamRepositoryException('invalidIndex', '索引集合内容无效');
        }
        result.add(
          _RawRepositoryCollection(
            name,
            List<Object?>.from(entry.value as List),
          ),
        );
      }
      return result;
    }
    if (collectionsValue is List) {
      final result = <_RawRepositoryCollection>[];
      final seen = <String>{};
      for (final item in collectionsValue) {
        if (item is! Map) {
          throw const StreamRepositoryException('invalidCollection', '索引集合无效');
        }
        final name = item['name'];
        if (name is! String || !_isSafeCollectionName(name)) {
          throw const StreamRepositoryException('invalidCollection', '索引集合名称无效');
        }
        if (!seen.add(name)) {
          throw const StreamRepositoryException('invalidCollection', '索引集合名称重复');
        }
        final items = item['rules'] ?? item['items'] ?? item['entries'];
        if (items is! List) {
          throw const StreamRepositoryException('invalidCollection', '索引集合缺少条目');
        }
        result.add(
          _RawRepositoryCollection(name, List<Object?>.from(items)),
        );
      }
      return result;
    }
    if (collectionsValue != null) {
      throw const StreamRepositoryException('invalidIndex', '索引集合结构无效');
    }
    final items = decoded['rules'] ?? decoded['items'] ?? decoded['entries'];
    if (items is! List) {
      throw const StreamRepositoryException('invalidIndex', '索引缺少规则集合');
    }
    var name = 'default';
    final rawName = decoded['name'];
    if (rawName != null) {
      if (rawName is! String || !_isSafeCollectionName(rawName.trim())) {
        throw const StreamRepositoryException('invalidCollection', '索引集合名称无效');
      }
      name = rawName.trim();
    }
    return <_RawRepositoryCollection>[
      _RawRepositoryCollection(name, List<Object?>.from(items)),
    ];
  }

  bool _isSafeCollectionName(String name) =>
      RegExp(r'^[A-Za-z0-9._-]{1,64}$').hasMatch(name) &&
      name != '.' &&
      name != '..';

  StreamRepositoryEntry _parseEntry(
    Object? raw, {
    required String collection,
    required int sourceOrder,
  }) {
    if (raw is! Map) {
      throw const _InvalidRepositoryEntry('invalidEntry', '索引条目必须为对象');
    }
    const knownKeys = <String>{
      'name',
      'version',
      'useNativePlayer',
      'antiCrawlerEnabled',
      'author',
      'lastUpdate',
      'requiredCapabilities',
      'requires',
      'capabilities',
    };
    final extra = <String, Object?>{};
    for (final entry in raw.entries) {
      final key = entry.key;
      if (key is! String) {
        throw const _InvalidRepositoryEntry('invalidEntry', '索引条目字段名必须为字符串');
      }
      if (StreamRuleSafety.isSensitiveKey(key)) {
        throw const _InvalidRepositoryEntry('secretMetadata', '索引条目包含敏感字段');
      }
      if (StreamRuleSafety.isDangerousKey(key)) {
        throw const _InvalidRepositoryEntry('dangerousMetadata', '索引条目包含危险字段');
      }
      if (!knownKeys.contains(key)) {
        extra[key] = _sanitizeMetadataValue(entry.value, depth: 1);
      }
    }

    final rawName = raw['name'];
    if (rawName is! String ||
        !StreamRepositoryLocation.isSafeRuleName(rawName)) {
      throw const _InvalidRepositoryEntry('unsafeRuleName', '规则名称不安全');
    }
    if (raw.containsKey('sha256') &&
        (raw['sha256'] is! String ||
            !RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(raw['sha256'] as String))) {
      throw const _InvalidRepositoryEntry('invalidDigest', '文件校验值格式有误');
    }
    final version = _parseVersion(raw['version']);
    final useNativePlayer = _parseBoolField(raw, 'useNativePlayer');
    final antiCrawlerEnabled = _parseBoolField(raw, 'antiCrawlerEnabled');
    final author = _parseOptionalText(raw['author'], 128);
    final lastUpdate = _parseUpdateField(raw['lastUpdate']);
    final requiredCapabilities = <String>[];
    final seenCapabilities = <String>{};
    for (final key in const <String>[
      'requiredCapabilities',
      'requires',
      'capabilities',
    ]) {
      if (!raw.containsKey(key)) continue;
      for (final capability in _parseCapabilityDeclaration(raw[key])) {
        if (seenCapabilities.add(capability)) {
          requiredCapabilities.add(capability);
        }
      }
    }
    return StreamRepositoryEntry(
      collection: collection,
      sourceOrder: sourceOrder,
      name: rawName,
      version: version,
      useNativePlayer: useNativePlayer,
      antiCrawlerEnabled: antiCrawlerEnabled,
      author: author,
      lastUpdate: lastUpdate,
      requiredCapabilities: List.unmodifiable(requiredCapabilities),
      extra: Map.unmodifiable(extra),
    );
  }

  String _parseVersion(Object? raw) {
    final String text;
    if (raw is String) {
      text = raw.trim();
    } else if (raw is num) {
      text = raw.toString();
    } else {
      throw const _InvalidRepositoryEntry('invalidVersion', '规则版本无效');
    }
    if (text.isEmpty || text.length > 64) {
      throw const _InvalidRepositoryEntry('invalidVersion', '规则版本无效');
    }
    _ensureSafeText(text, 'invalidVersion', '规则版本无效');
    return text;
  }

  bool _parseBoolField(Map<dynamic, dynamic> raw, String key) {
    if (!raw.containsKey(key)) return false;
    final value = raw[key];
    if (value is! bool) {
      throw const _InvalidRepositoryEntry('invalidField', '索引字段类型无效');
    }
    return value;
  }

  String? _parseOptionalText(Object? raw, int maxLength) {
    if (raw == null) return null;
    if (raw is! String) {
      throw const _InvalidRepositoryEntry('invalidField', '索引文本字段类型无效');
    }
    final cleaned = raw.replaceAll(RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]'), '').trim();
    if (cleaned.isEmpty) return null;
    if (cleaned.length > maxLength) {
      throw const _InvalidRepositoryEntry('invalidField', '索引文本字段过长');
    }
    _ensureSafeText(cleaned, 'invalidField', '索引文本字段不安全');
    return cleaned;
  }

  String? _parseUpdateField(Object? raw) {
    if (raw == null) return null;
    if (raw is String || raw is num) {
      final text = raw.toString().trim();
      if (text.isEmpty) return null;
      if (text.length > 64) {
        throw const _InvalidRepositoryEntry('invalidField', '更新时间字段过长');
      }
      _ensureSafeText(text, 'invalidField', '更新时间字段不安全');
      return text;
    }
    throw const _InvalidRepositoryEntry('invalidField', '更新时间字段类型无效');
  }

  void _ensureSafeText(String value, String code, String message) {
    if (StreamRuleSafety.containsSecretValue(value)) {
      throw const _InvalidRepositoryEntry('secretMetadata', '索引条目包含敏感内容');
    }
    if (StreamRuleSafety.containsDangerousValue(value)) {
      throw const _InvalidRepositoryEntry('dangerousMetadata', '索引条目包含危险内容');
    }
  }

  Object? _sanitizeMetadataValue(Object? value, {required int depth}) {
    if (depth > 8) {
      throw const _InvalidRepositoryEntry('invalidMetadata', '索引元数据嵌套过深');
    }
    if (value == null || value is bool) return value;
    if (value is num) {
      if (!value.isFinite) {
        throw const _InvalidRepositoryEntry('invalidMetadata', '索引元数据数值无效');
      }
      return value;
    }
    if (value is String) {
      if (value.length > 512) {
        throw const _InvalidRepositoryEntry('invalidMetadata', '索引元数据字符串过长');
      }
      _ensureSafeText(value, 'invalidMetadata', '索引元数据不安全');
      return value;
    }
    if (value is List) {
      if (value.length > 100) {
        throw const _InvalidRepositoryEntry('invalidMetadata', '索引元数据数组过长');
      }
      return List<Object?>.unmodifiable(<Object?>[
        for (final item in value)
          _sanitizeMetadataValue(item, depth: depth + 1),
      ]);
    }
    if (value is Map) {
      if (value.length > 100) {
        throw const _InvalidRepositoryEntry('invalidMetadata', '索引元数据对象过大');
      }
      final result = <String, Object?>{};
      for (final entry in value.entries) {
        final key = entry.key;
        if (key is! String) {
          throw const _InvalidRepositoryEntry('invalidMetadata', '索引元数据字段名无效');
        }
        if (StreamRuleSafety.isSensitiveKey(key)) {
          throw const _InvalidRepositoryEntry('secretMetadata', '索引元数据包含敏感字段');
        }
        if (StreamRuleSafety.isDangerousKey(key)) {
          throw const _InvalidRepositoryEntry('dangerousMetadata', '索引元数据包含危险字段');
        }
        result[key] = _sanitizeMetadataValue(entry.value, depth: depth + 1);
      }
      return Map<String, Object?>.unmodifiable(result);
    }
    throw const _InvalidRepositoryEntry('invalidMetadata', '索引元数据类型无效');
  }

  List<String> _parseCapabilityDeclaration(Object? raw) {
    final result = <String>[];
    if (raw is List) {
      if (raw.length > 32) {
        throw const _InvalidRepositoryEntry('invalidCapability', '能力声明数量超限');
      }
      for (final item in raw) {
        if (item is! String) {
          throw const _InvalidRepositoryEntry('invalidCapability', '能力声明无效');
        }
        final normalized = _normalizeCapability(item);
        if (normalized == null) {
          throw const _InvalidRepositoryEntry('invalidCapability', '能力声明无效');
        }
        result.add(normalized);
      }
      return result;
    }
    if (raw is Map) {
      if (raw.length > 32) {
        throw const _InvalidRepositoryEntry('invalidCapability', '能力声明数量超限');
      }
      for (final entry in raw.entries) {
        final key = entry.key;
        if (key is! String || entry.value is! bool) {
          throw const _InvalidRepositoryEntry('invalidCapability', '能力声明无效');
        }
        final normalized = _normalizeCapability(key);
        if (normalized == null) {
          throw const _InvalidRepositoryEntry('invalidCapability', '能力声明无效');
        }
        if (entry.value as bool) result.add(normalized);
      }
      return result;
    }
    throw const _InvalidRepositoryEntry('invalidCapability', '能力声明类型无效');
  }
}

final class _RawRepositoryCollection {
  const _RawRepositoryCollection(this.name, this.items);

  final String name;
  final List<Object?> items;
}

final class _InvalidRepositoryEntry implements Exception {
  const _InvalidRepositoryEntry(this.code, this.message);

  final String code;
  final String message;
}

final class StreamRepositoryPayloadInspection {
  const StreamRepositoryPayloadInspection._({
    required this.kind,
    this.index,
    this.importBatch,
  });

  final StreamRepositoryPayloadKind kind;
  final StreamRepositoryIndex? index;
  final StreamRuleImportBatch? importBatch;
}

abstract final class StreamRepositoryPayloadInspector {
  static String? _unsupportedFormat(Object? value) {
    if (value is Map) {
      if (value.containsKey('schemaVersion') &&
          value.containsKey('mediaSources')) {
        return '外部订阅包（schemaVersion + mediaSources）';
      }
      if (value.containsKey('api_site')) return 'CMS 站点列表（api_site）';
    }
    bool isBt(Object? item) {
      if (item is String) {
        return item.trimLeft().toLowerCase().startsWith('magnet:');
      }
      if (item is! Map) return false;
      const keys = {
        'bt',
        'magnet',
        'magnets',
        'magneturi',
        'magneturl',
        'torrent',
        'torrents',
        'torrenturl',
        'infohash',
        'btih',
      };
      final type = item['type'];
      if (type is String &&
          const {
            'bt',
            'magnet',
            'torrent',
            'bittorrent',
          }.contains(type.toLowerCase())) {
        return true;
      }
      return item.keys.whereType<String>().any(
            (key) => keys.contains(key.toLowerCase().replaceAll('_', '')),
          ) ||
          item.values.whereType<String>().any(isBt);
    }

    if (isBt(value) || (value is List && value.any(isBt))) return 'BT / 磁力清单';
    if (value is Map) {
      for (final key in ['items', 'entries', 'rules', 'sources']) {
        final items = value[key];
        if (items is List && items.any(isBt)) return 'BT / 磁力清单';
      }
    }
    return null;
  }

  static StreamRepositoryPayloadInspection inspectBytes(
    List<int> bytes, {
    String? contentType,
    int maxEntries = 200,
  }) =>
      inspectText(
        utf8.decode(bytes, allowMalformed: false),
        contentType: contentType,
        maxEntries: maxEntries,
      );

  static StreamRepositoryPayloadInspection inspectText(
    String text, {
    String? contentType,
    int maxEntries = 200,
    StreamRepositoryIndexParser parser = const StreamRepositoryIndexParser(),
    bool remote = false,
    StreamRuleImporter importer = const StreamRuleImporter(),
  }) {
    final trimmed = text.trimLeft();
    if (contentType?.toLowerCase().contains('text/html') == true ||
        StreamRepositoryPayloadClassifier._htmlStart.hasMatch(trimmed)) {
      return const StreamRepositoryPayloadInspection._(
        kind: StreamRepositoryPayloadKind.webPage,
      );
    }
    if (trimmed.toLowerCase().startsWith('magnet:')) {
      throw const StreamRepositoryException(
        'unsupportedFormat',
        '检测到 BT / 磁力链接，当前仅支持 Kazumi 标准声明式规则格式。',
      );
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(trimmed);
    } on FormatException {
      if (remote) {
        throw const StreamRepositoryException('invalidJson', '解析失败：JSON 语法错误。');
      }
      return const StreamRepositoryPayloadInspection._(
        kind: StreamRepositoryPayloadKind.unknown,
      );
    }
    final unsupported = _unsupportedFormat(decoded);
    if (unsupported != null) {
      throw StreamRepositoryException(
        'unsupportedFormat',
        '检测到$unsupported，当前仅支持 Kazumi 标准声明式规则格式。',
      );
    }
    final kind = StreamRepositoryPayloadClassifier._classifyDecoded(decoded);
    if (remote && kind == StreamRepositoryPayloadKind.ruleBatch) {
      throw const StreamRepositoryException(
        'notIndex',
        '请提供 Kazumi 仓库索引或单站 JSON 规则。',
      );
    }
    switch (kind) {
      case StreamRepositoryPayloadKind.ruleIndex:
        return StreamRepositoryPayloadInspection._(
          kind: kind,
          index: parser._parseDecoded(decoded, maxEntries),
        );
      case StreamRepositoryPayloadKind.singleRule:
      case StreamRepositoryPayloadKind.ruleBatch:
        return StreamRepositoryPayloadInspection._(
          kind: kind,
          importBatch: importer.importPayload(decoded),
        );
      case StreamRepositoryPayloadKind.webPage:
      case StreamRepositoryPayloadKind.unknown:
        return StreamRepositoryPayloadInspection._(kind: kind);
    }
  }
}

final class StreamRepositoryLimits {
  StreamRepositoryLimits({
    this.maxIndexBytes = 512 * 1024,
    this.maxRuleBytes = 256 * 1024,
    this.maxBatchBytes = 1024 * 1024,
    this.maxEntries = 200,
    this.concurrency = 2,
    this.timeout = const Duration(seconds: 8),
  }) {
    if (maxIndexBytes <= 0) {
      throw ArgumentError.value(maxIndexBytes, 'maxIndexBytes');
    }
    if (maxRuleBytes <= 0) {
      throw ArgumentError.value(maxRuleBytes, 'maxRuleBytes');
    }
    if (maxBatchBytes <= 0) {
      throw ArgumentError.value(maxBatchBytes, 'maxBatchBytes');
    }
    if (maxEntries <= 0) {
      throw ArgumentError.value(maxEntries, 'maxEntries');
    }
    if (concurrency <= 0 || concurrency > 2) {
      throw ArgumentError.value(concurrency, 'concurrency');
    }
    if (timeout <= Duration.zero) {
      throw ArgumentError.value(timeout, 'timeout');
    }
  }

  final int maxIndexBytes;
  final int maxRuleBytes;
  final int maxBatchBytes;
  final int maxEntries;
  final int concurrency;
  final Duration timeout;
}

final class StreamRepositoryCapabilities {
  const StreamRepositoryCapabilities.standard()
      : supported = const <String>{
          'nativeplayer',
          'xpath',
          'api',
          'mulisources',
          'webview',
          'anticrawler',
        },
        knownUnsupported = const <String>{};

  const StreamRepositoryCapabilities({
    required this.supported,
    required this.knownUnsupported,
  });

  final Set<String> supported;
  final Set<String> knownUnsupported;

  StreamRepositoryCapabilityVerdict evaluate(Iterable<String> required) {
    final supportedLower =
        supported.map((value) => value.trim().toLowerCase()).toSet();
    final unsupportedLower =
        knownUnsupported.map((value) => value.trim().toLowerCase()).toSet();
    final unknown = <String>[];
    final unsupported = <String>[];
    for (final raw in required) {
      final capability = raw.trim().toLowerCase();
      if (capability.isEmpty) continue;
      if (supportedLower.contains(capability)) continue;
      if (unsupportedLower.contains(capability)) {
        unsupported.add(capability);
      } else {
        unknown.add(capability);
      }
    }
    return StreamRepositoryCapabilityVerdict(
      unknown: List.unmodifiable(unknown),
      unsupported: List.unmodifiable(unsupported),
    );
  }
}

final class StreamRepositoryCapabilityVerdict {
  const StreamRepositoryCapabilityVerdict({
    required this.unknown,
    required this.unsupported,
  });

  final List<String> unknown;
  final List<String> unsupported;

  bool get allowed => unknown.isEmpty && unsupported.isEmpty;
}

final class StreamRepositoryFetchResponse {
  StreamRepositoryFetchResponse._({
    required this.ok,
    required this.statusCode,
    required this.headers,
    required this.bodyBytes,
    required this.uri,
    required this.failureCode,
    required this.failureMessage,
  });

  factory StreamRepositoryFetchResponse.success({
    required int statusCode,
    required Map<String, String> headers,
    required List<int> bodyBytes,
    required Uri uri,
  }) =>
      StreamRepositoryFetchResponse._(
        ok: true,
        statusCode: statusCode,
        headers: Map<String, String>.unmodifiable(headers),
        bodyBytes: Uint8List.fromList(bodyBytes),
        uri: uri,
        failureCode: null,
        failureMessage: null,
      );

  factory StreamRepositoryFetchResponse.failure(
    String code,
    String message, {
    int? statusCode,
  }) =>
      StreamRepositoryFetchResponse._(
        ok: false,
        statusCode: statusCode ?? 0,
        headers: const <String, String>{},
        bodyBytes: Uint8List(0),
        uri: null,
        failureCode: code,
        failureMessage: message,
      );

  final bool ok;
  final int statusCode;
  final Map<String, String> headers;
  final Uint8List bodyBytes;
  final Uri? uri;
  final String? failureCode;
  final String? failureMessage;

  @override
  String toString() =>
      'StreamRepositoryFetchResponse(ok=$ok, statusCode=$statusCode, bytes=${bodyBytes.length})';
}

abstract interface class StreamRepositoryFetcher {
  Future<StreamRepositoryFetchResponse> fetch(
    Uri uri, {
    required int maxBytes,
    StreamRequestCancellation? cancellation,
  });
}

final class StreamTransportRepositoryFetcher implements StreamRepositoryFetcher {
  StreamTransportRepositoryFetcher(this.transport);

  final StreamTransport transport;

  @override
  Future<StreamRepositoryFetchResponse> fetch(
    Uri uri, {
    required int maxBytes,
    StreamRequestCancellation? cancellation,
  }) async {
    final result = await transport.getNoRedirect(
      uri,
      maxBytes: maxBytes,
      cancellation: cancellation,
    );
    if (result.proxyUnavailable) {
      return StreamRepositoryFetchResponse.failure('proxyUnavailable', result.safeMessage);
    }
    final response = result.response;
    if (!result.ok || response == null || result.redirects != 0) {
      final status = result.ok
          ? StreamFetchStatus.blockedRedirect
          : result.status;
      return StreamRepositoryFetchResponse.failure(
        status.name,
        status.safeMessage,
        statusCode: result.statusCode,
      );
    }
    return StreamRepositoryFetchResponse.success(
      statusCode: response.statusCode,
      headers: response.headers,
      bodyBytes: response.bodyBytes,
      uri: response.uri,
    );
  }
}

final class StreamRepositorySourceDeclaration {
  const StreamRepositorySourceDeclaration({
    required this.directoryUri,
    required this.indexUri,
    required this.requestHost,
    required this.origin,
    required this.indexDigest,
    required this.indexByteLength,
    required this.collectionNames,
    required this.entries,
    required this.rejectedEntries,
  });

  final Uri directoryUri;
  final Uri indexUri;
  final String requestHost;
  final String origin;
  final String indexDigest;
  final int indexByteLength;
  final List<String> collectionNames;
  final List<StreamRepositoryEntry> entries;
  final List<StreamRepositoryRejectedEntry> rejectedEntries;

  String get notice => '来源由用户显式指定；索引顺序不代表热度或可播性。';

  Map<String, Object?> toJson() => <String, Object?>{
        'directoryUri': directoryUri.toString(),
        'indexUri': indexUri.toString(),
        'requestHost': requestHost,
        'origin': origin,
        'indexDigest': indexDigest,
        'indexByteLength': indexByteLength,
        'collections': collectionNames,
        'entries': <Map<String, Object?>>[
          for (final entry in entries)
            <String, Object?>{
              ...entry.toJson(),
              'playable': false,
            },
        ],
        'rejectedEntries': rejectedEntries
            .map((entry) => entry.toJson())
            .toList(growable: false),
        'notice': notice,
      };

  @override
  String toString() =>
      'StreamRepositorySourceDeclaration($requestHost, $indexDigest)';
}

final class StreamRepositoryIndexSnapshot {
  StreamRepositoryIndexSnapshot._({
    required this.location,
    required this.index,
    required this.declaration,
    required this.indexDigest,
    required this.indexByteLength,
    required Uint8List indexBytes,
  }) : _indexBytes = Uint8List.fromList(indexBytes);

  final StreamRepositoryLocation location;
  final StreamRepositoryIndex index;
  final StreamRepositorySourceDeclaration declaration;
  final String indexDigest;
  final int indexByteLength;
  final Uint8List _indexBytes;

  String get requestHost => location.host;
  String get origin => location.origin;
  Uri get directoryUri => location.directoryUri;
  Uri get indexUri => location.indexUri;
  List<StreamRepositoryEntry> get entries => index.entries;
  List<StreamRepositoryCollection> get collections => index.collections;
  List<StreamRepositoryRejectedEntry> get rejectedEntries =>
      index.rejectedEntries;

  String recomputeIndexDigest() => sha256.convert(_indexBytes).toString();

  @override
  String toString() =>
      'StreamRepositoryIndexSnapshot($requestHost, $indexDigest)';
}

final class StreamRepositoryPendingRule {
  StreamRepositoryPendingRule._({
    required this.entry,
    required this.ruleUri,
    required this.digest,
    required this.indexDigest,
    required Uint8List bytes,
    required this._document,
    required this._compiled,
    required this._preview,
  }) : _bytes = Uint8List.fromList(bytes);

  final StreamRepositoryEntry entry;
  final Uri ruleUri;
  final String digest;
  final String indexDigest;
  final Uint8List _bytes;
  final StreamRuleDocument _document;
  final CompiledStreamRule _compiled;
  final StreamRulePreview _preview;

  int get byteLength => _bytes.length;
  StreamRulePreview get preview => _preview;

  String recomputeDigest() => sha256.convert(_bytes).toString();

  bool matchesDigest(String expected) =>
      _constantTimeEquals(recomputeDigest(), expected.trim().toLowerCase());

  @override
  String toString() =>
      'StreamRepositoryPendingRule(${entry.key}, $digest)';
}

final class StreamRepositoryRuleResult {
  const StreamRepositoryRuleResult({
    required this.entry,
    required this.status,
    this.code = '',
    this.message = '',
    this.statusCode,
    this.ruleUri,
    this.digest,
    this.byteLength,
    this.preview,
    this.requiredCapabilities = const <String>[],
    this.unknownCapabilities = const <String>[],
    this.unsupportedCapabilities = const <String>[],
    this.rule,
    this.compiled,
    this.pending,
  });

  final StreamRepositoryEntry entry;
  final StreamRepositoryRuleStatus status;
  final String code;
  final String message;
  final int? statusCode;
  final Uri? ruleUri;
  final String? digest;
  final int? byteLength;
  final StreamRulePreview? preview;
  final List<String> requiredCapabilities;
  final List<String> unknownCapabilities;
  final List<String> unsupportedCapabilities;
  final StreamRuleDocument? rule;
  final CompiledStreamRule? compiled;
  final StreamRepositoryPendingRule? pending;

  bool get declarativeReady =>
      status == StreamRepositoryRuleStatus.pendingConfirmation ||
      status == StreamRepositoryRuleStatus.confirmed;

  bool get livePlayable => false;

  Map<String, Object?> toJson() => <String, Object?>{
        'entry': entry.key,
        'collection': entry.collection,
        'name': entry.name,
        'version': entry.version,
        'status': status.name,
        'code': code,
        if (message.isNotEmpty) 'message': message,
        if (statusCode != null) 'statusCode': statusCode,
        if (ruleUri != null) 'requestHost': ruleUri!.host.toLowerCase(),
        if (ruleUri != null) 'requestUri': ruleUri.toString(),
        if (digest != null) 'digest': digest,
        if (byteLength != null) 'byteLength': byteLength,
        'requiredCapabilities': requiredCapabilities,
        if (unknownCapabilities.isNotEmpty)
          'unknownCapabilities': unknownCapabilities,
        if (unsupportedCapabilities.isNotEmpty)
          'unsupportedCapabilities': unsupportedCapabilities,
        'declarativeReady': declarativeReady,
        'livePlayable': livePlayable,
        if (preview != null) 'preview': preview!.toJson(),
      };

  @override
  String toString() =>
      'StreamRepositoryRuleResult(${entry.key}, ${status.name}, digest=$digest)';
}

final class StreamRepositoryDownloadBatch {
  const StreamRepositoryDownloadBatch({required this.results});

  final List<StreamRepositoryRuleResult> results;

  StreamRepositoryRuleResult? resultFor(String entryKey) {
    for (final result in results) {
      if (result.entry.key == entryKey) return result;
    }
    return null;
  }

  List<StreamRepositoryRuleResult> get failed => List.unmodifiable(
        results.where(
          (result) =>
              result.status == StreamRepositoryRuleStatus.failed ||
              result.status == StreamRepositoryRuleStatus.notFetched,
        ),
      );

  int get totalBytes => results.fold<int>(
        0,
        (sum, result) => sum + (result.byteLength ?? 0),
      );
}

final class StreamRepositoryClient {
  StreamRepositoryClient({
    required this.fetcher,
    StreamRepositoryLimits? limits,
    this.capabilities = const StreamRepositoryCapabilities.standard(),
    this.importer = const StreamRuleImporter(),
    this.parser = const StreamRepositoryIndexParser(),
  }) : limits = limits ?? StreamRepositoryLimits();

  final StreamRepositoryFetcher fetcher;
  final StreamRepositoryLimits limits;
  final StreamRepositoryCapabilities capabilities;
  final StreamRuleImporter importer;
  final StreamRepositoryIndexParser parser;
  final Set<String> _revokedDirectories = <String>{};

  void revoke(StreamRepositoryIndexSnapshot snapshot) {
    _revokedDirectories.add(snapshot.directoryUri.toString());
  }

  void revokeSource(String directoryOrIndexUrl) {
    final location = StreamRepositoryLocation.parse(directoryOrIndexUrl);
    _revokedDirectories.add(location.directoryUri.toString());
  }

  bool isRevoked(StreamRepositoryIndexSnapshot snapshot) =>
      _revokedDirectories.contains(snapshot.directoryUri.toString());

  Future<StreamRepositoryIndexSnapshot> loadIndex(
    String directoryOrIndexUrl, {
    StreamRequestCancellation? cancellation,
  }) {
    return loadIndexLocation(
      StreamRepositoryLocation.parse(directoryOrIndexUrl),
      cancellation: cancellation,
    );
  }

  Future<StreamRepositoryIndexSnapshot> loadIndexLocation(
    StreamRepositoryLocation location, {
    StreamRequestCancellation? cancellation,
  }) async {
    final preview = await loadPreview(location, cancellation: cancellation);
    return preview.index ??
        (throw const StreamRepositoryException(
          'notIndex',
          '这是单站规则，请使用“确认范围并读取”直导。更新仓库需要索引。',
        ));
  }

  Future<({StreamRepositoryIndexSnapshot? index, String? singleRule})>
  loadPreview(
    StreamRepositoryLocation location, {
    StreamRequestCancellation? cancellation,
  }) async {
    if (_revokedDirectories.contains(location.directoryUri.toString())) {
      throw const StreamRepositoryException('revoked', '来源已撤销');
    }
    if (cancellation?.isCancelled ?? false) {
      throw const StreamRepositoryException('cancelled', '请求已取消');
    }
    final response = await _fetchChecked(
      location.indexUri,
      maxBytes: limits.maxIndexBytes,
      cancellation: cancellation,
    );
    final body = _decodeBody(
      response.bodyBytes,
      response.headers,
      limits.maxIndexBytes,
    );
    final String text;
    try {
      text = utf8.decode(body);
    } on FormatException {
      throw const StreamRepositoryException(
        'invalidEncoding',
        '响应解码失败，需要 UTF-8。',
      );
    }
    final inspection = StreamRepositoryPayloadInspector.inspectText(
      text,
      contentType: _header(response.headers, 'content-type'),
      maxEntries: limits.maxEntries,
      parser: parser,
      importer: importer,
      remote: true,
    );
    if (inspection.kind == StreamRepositoryPayloadKind.webPage) {
      throw const StreamRepositoryException(
        'webPageDetected',
        '收到 HTML 网页，请提供 JSON 文件地址。',
      );
    }
    if (inspection.kind == StreamRepositoryPayloadKind.singleRule) {
      if (body.length > limits.maxRuleBytes) {
        throw const StreamRepositoryException('responseTooLarge', '单站规则超过大小限制');
      }
      if (inspection.importBatch!.persistedRules.length != 1) {
        throw const StreamRepositoryException(
          'invalidRule',
          '单站规则验证失败，请检查 Kazumi 声明式规则字段和权限。',
        );
      }
      return (index: null, singleRule: text);
    }
    final index = inspection.index;
    if (index == null) {
      throw const StreamRepositoryException(
        'notIndex',
        '无法识别该 JSON，当前仅支持 Kazumi 标准声明式规则格式。',
      );
    }
    final digest = sha256.convert(body).toString();
    final declaration = StreamRepositorySourceDeclaration(
      directoryUri: location.directoryUri,
      indexUri: location.indexUri,
      requestHost: location.host,
      origin: location.origin,
      indexDigest: digest,
      indexByteLength: body.length,
      collectionNames: List.unmodifiable(
        index.collections.map((collection) => collection.name),
      ),
      entries: index.entries,
      rejectedEntries: index.rejectedEntries,
    );
    final snapshot = StreamRepositoryIndexSnapshot._(
      location: location,
      index: index,
      declaration: declaration,
      indexDigest: digest,
      indexByteLength: body.length,
      indexBytes: body,
    );
    return (index: snapshot, singleRule: null);
  }

  Future<StreamRepositoryDownloadBatch> downloadRules(
    StreamRepositoryIndexSnapshot snapshot, {
    StreamRequestCancellation? cancellation,
    Set<String>? keys,
  }) async {
    final selected = keys == null
        ? snapshot.entries
        : snapshot.entries
            .where((entry) => keys.contains(entry.key))
            .toList(growable: false);
    if (isRevoked(snapshot)) {
      return StreamRepositoryDownloadBatch(
        results: List.unmodifiable(<StreamRepositoryRuleResult>[
          for (final entry in selected)
            _result(
              entry,
              StreamRepositoryRuleStatus.notFetched,
              code: 'revoked',
              message: '来源已撤销',
            ),
        ]),
      );
    }
    final results = List<StreamRepositoryRuleResult?>.filled(
      selected.length,
      null,
    );
    final budget = _BatchBudget(limits.maxBatchBytes);
    var next = 0;

    Future<void> worker() async {
      while (true) {
        if (next >= selected.length) return;
        final index = next;
        next += 1;
        results[index] = await _processEntry(
          snapshot,
          selected[index],
          cancellation: cancellation,
          budget: budget,
        );
      }
    }

    final workerCount =
        limits.concurrency < selected.length ? limits.concurrency : selected.length;
    if (workerCount > 0) {
      await Future.wait(<Future<void>>[
        for (var i = 0; i < workerCount; i++) worker(),
      ]);
    }
    return StreamRepositoryDownloadBatch(
      results: List.unmodifiable(results.whereType<StreamRepositoryRuleResult>()),
    );
  }

  Future<StreamRepositoryRuleResult> retryEntry(
    StreamRepositoryIndexSnapshot snapshot,
    String entryKey, {
    StreamRequestCancellation? cancellation,
  }) async {
    for (final entry in snapshot.entries) {
      if (entry.key == entryKey) {
        if (isRevoked(snapshot)) {
          return _result(
            entry,
            StreamRepositoryRuleStatus.notFetched,
            code: 'revoked',
            message: '来源已撤销',
          );
        }
        return _processEntry(
          snapshot,
          entry,
          cancellation: cancellation,
          budget: _BatchBudget(limits.maxBatchBytes),
        );
      }
    }
    throw const StreamRepositoryException('entryNotFound', '未找到索引条目');
  }

  StreamRepositoryRuleResult confirmRule(
    StreamRepositoryIndexSnapshot snapshot,
    StreamRepositoryPendingRule pending, {
    required String expectedDigest,
  }) {
    if (isRevoked(snapshot)) {
      return _result(
        pending.entry,
        StreamRepositoryRuleStatus.rejected,
        code: 'revoked',
        message: '来源已撤销',
        ruleUri: pending.ruleUri,
        digest: pending.digest,
        byteLength: pending.byteLength,
        preview: pending.preview,
      );
    }
    final indexDigest = snapshot.recomputeIndexDigest();
    final ruleDigest = pending.recomputeDigest();
    final expected = expectedDigest.trim().toLowerCase();
    final valid = _constantTimeEquals(indexDigest, snapshot.indexDigest) &&
        _constantTimeEquals(pending.indexDigest, snapshot.indexDigest) &&
        _constantTimeEquals(ruleDigest, pending.digest) &&
        _constantTimeEquals(ruleDigest, expected) &&
        snapshot.requestHost == pending.ruleUri.host.toLowerCase();
    if (!valid) {
      return _result(
        pending.entry,
        StreamRepositoryRuleStatus.rejected,
        code: 'digestMismatch',
        message: '确认前摘要校验失败',
        ruleUri: pending.ruleUri,
        digest: pending.digest,
        byteLength: pending.byteLength,
        preview: pending.preview,
        pending: pending,
      );
    }
    return _result(
      pending.entry,
      StreamRepositoryRuleStatus.confirmed,
      ruleUri: pending.ruleUri,
      digest: ruleDigest,
      byteLength: pending.byteLength,
      preview: pending.preview,
      rule: pending._document,
      compiled: pending._compiled,
    );
  }

  StreamRepositoryDownloadBatch confirmBatch(
    StreamRepositoryIndexSnapshot snapshot,
    StreamRepositoryDownloadBatch batch, {
    required Map<String, String> expectedDigests,
  }) {
    final results = <StreamRepositoryRuleResult>[];
    for (final result in batch.results) {
      final pending = result.pending;
      if (pending == null) {
        results.add(result);
        continue;
      }
      if (isRevoked(snapshot)) {
        results.add(
          _result(
            result.entry,
            StreamRepositoryRuleStatus.rejected,
            code: 'revoked',
            message: '来源已撤销',
            ruleUri: result.ruleUri,
            digest: result.digest,
            byteLength: result.byteLength,
            preview: result.preview,
          ),
        );
        continue;
      }
      final expected = expectedDigests[result.entry.key];
      if (expected == null) {
        results.add(
          _result(
            result.entry,
            StreamRepositoryRuleStatus.rejected,
            code: 'digestMismatch',
            message: '确认前摘要校验失败',
            ruleUri: result.ruleUri,
            digest: result.digest,
            byteLength: result.byteLength,
            preview: result.preview,
            pending: pending,
          ),
        );
        continue;
      }
      results.add(
        confirmRule(snapshot, pending, expectedDigest: expected),
      );
    }
    return StreamRepositoryDownloadBatch(results: List.unmodifiable(results));
  }

  Future<StreamRepositoryRuleResult> _processEntry(
    StreamRepositoryIndexSnapshot snapshot,
    StreamRepositoryEntry entry, {
    required StreamRequestCancellation? cancellation,
    required _BatchBudget budget,
  }) async {
    if (cancellation?.isCancelled ?? false) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.notFetched,
        code: 'cancelled',
        message: '请求已取消',
      );
    }
    if (isRevoked(snapshot)) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.notFetched,
        code: 'revoked',
        message: '来源已撤销',
      );
    }
    final entryCapabilities = <String>[
      ...entry.requiredCapabilities,
      if (entry.useNativePlayer) 'nativeplayer',
      if (entry.antiCrawlerEnabled) 'anticrawler',
    ];
    final preVerdict = capabilities.evaluate(entryCapabilities);
    if (preVerdict.unknown.isNotEmpty) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.disabledUnknownCapability,
        code: 'unknownCapability',
        message: '规则需要无法识别的功能，已停用。',
        requiredCapabilities: entryCapabilities,
        unknownCapabilities: preVerdict.unknown,
      );
    }
    if (preVerdict.unsupported.isNotEmpty) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.disabledUnsupportedCapability,
        code: 'unsupportedCapability',
        message: '当前版本不支持这条规则需要的功能，已停用。',
        requiredCapabilities: entryCapabilities,
        unsupportedCapabilities: preVerdict.unsupported,
      );
    }
    final Uri ruleUri;
    try {
      ruleUri = snapshot.location.ruleUriFor(entry.name);
    } on StreamRepositoryException catch (error) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.rejected,
        code: error.code,
        message: error.message,
        requiredCapabilities: entryCapabilities,
      );
    }
    if (budget.exceeded) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.failed,
        code: 'batchLimitExceeded',
        message: '整批下载体积超过限制',
        ruleUri: ruleUri,
        requiredCapabilities: entryCapabilities,
      );
    }

    final StreamRepositoryFetchResponse fetched;
    final Uint8List decoded;
    try {
      fetched = await _fetchChecked(
        ruleUri,
        maxBytes: limits.maxRuleBytes,
        cancellation: cancellation,
      );
      decoded = _decodeBody(
        fetched.bodyBytes,
        fetched.headers,
        limits.maxRuleBytes,
      );
    } on StreamRepositoryException catch (error) {
      final status = error.code == 'cancelled'
          ? StreamRepositoryRuleStatus.notFetched
          : StreamRepositoryRuleStatus.failed;
      return _result(
        entry,
        status,
        code: error.code,
        message: error.message,
        statusCode: error.statusCode,
        ruleUri: ruleUri,
        requiredCapabilities: entryCapabilities,
      );
    }
    if (cancellation?.isCancelled ?? false) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.notFetched,
        code: 'cancelled',
        message: '请求已取消',
        ruleUri: ruleUri,
        requiredCapabilities: entryCapabilities,
      );
    }
    if (!budget.tryReserve(decoded.length)) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.failed,
        code: 'batchLimitExceeded',
        message: '整批下载体积超过限制',
        ruleUri: ruleUri,
        requiredCapabilities: entryCapabilities,
      );
    }

    final digest = sha256.convert(decoded).toString();
    final expected = entry.extra['sha256'];
    if (expected is String && expected.toLowerCase() != digest) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.rejected,
        code: 'digestMismatch',
        message: '文件与仓库公布的内容不一致，已拒绝安装。',
        ruleUri: ruleUri,
        digest: digest,
        byteLength: decoded.length,
      );
    }
    final StreamRuleImportBatch importBatch;
    try {
      final inspection = StreamRepositoryPayloadInspector.inspectText(
        utf8.decode(decoded),
        contentType: _header(fetched.headers, 'content-type'),
        remote: true,
        importer: importer,
        maxEntries: limits.maxEntries,
      );
      if (inspection.kind == StreamRepositoryPayloadKind.webPage) {
        throw const StreamRepositoryException(
          'webPageDetected',
          '收到 HTML 网页，无法作为规则导入。',
        );
      }
      if (inspection.kind != StreamRepositoryPayloadKind.singleRule) {
        throw const StreamRepositoryException(
          'notSingleRule',
          '规则文件不是单条 Kazumi 声明式规则。',
        );
      }
      importBatch = inspection.importBatch!;
    } on StreamRepositoryException catch (error) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.rejected,
        code: error.code,
        message: error.message,
        ruleUri: ruleUri,
        digest: digest,
        byteLength: decoded.length,
        requiredCapabilities: entryCapabilities,
      );
    } on FormatException {
      return _result(
        entry,
        StreamRepositoryRuleStatus.rejected,
        code: 'invalidEncoding',
        message: '规则解码失败，需要 UTF-8。',
        requiredCapabilities: entryCapabilities,
        ruleUri: ruleUri,
        digest: digest,
        byteLength: decoded.length,
      );
    }
    if (importBatch.entries.length != 1) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.rejected,
        code: 'invalidRule',
        message: '规则导入结果无效',
        ruleUri: ruleUri,
        digest: digest,
        byteLength: decoded.length,
        requiredCapabilities: entryCapabilities,
      );
    }
    final importEntry = importBatch.entries.single;
    final rule = importEntry.rule;
    final compiled = importEntry.compiled;
    final preview = importEntry.preview;
    if (importEntry.disposition != StreamRuleImportDisposition.added ||
        rule == null ||
        compiled == null ||
        preview == null) {
      final code = importEntry.diagnostics.isEmpty
          ? importEntry.disposition.name
          : importEntry.diagnostics.first.code;
      return _result(
        entry,
        StreamRepositoryRuleStatus.rejected,
        code: code,
        message: importEntry.diagnostics.isEmpty
            ? '无法读取规则，请检查文件格式。'
            : importEntry.diagnostics.first.userMessage,
        ruleUri: ruleUri,
        digest: digest,
        byteLength: decoded.length,
        preview: preview,
        requiredCapabilities: entryCapabilities,
      );
    }
    if (rule.declaredVersion != entry.version) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.versionMismatch,
        code: 'versionMismatch',
        message: '规则版本与索引声明不一致',
        ruleUri: ruleUri,
        digest: digest,
        byteLength: decoded.length,
        preview: preview,
        requiredCapabilities: entryCapabilities,
      );
    }
    final ruleCapabilities = _ruleCapabilities(rule.payload, preview);
    if (ruleCapabilities.malformed) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.rejected,
        code: 'invalidCapabilityDeclaration',
        message: '规则能力声明无效',
        ruleUri: ruleUri,
        digest: digest,
        byteLength: decoded.length,
        preview: preview,
        requiredCapabilities: entryCapabilities,
      );
    }
    final combined = <String>[];
    final seenCapabilities = <String>{};
    for (final capability in <String>[
      ...entryCapabilities,
      ...ruleCapabilities.capabilities,
    ]) {
      final normalized = capability.trim().toLowerCase();
      if (normalized.isNotEmpty && seenCapabilities.add(normalized)) {
        combined.add(normalized);
      }
    }
    final verdict = capabilities.evaluate(combined);
    if (verdict.unknown.isNotEmpty) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.disabledUnknownCapability,
        code: 'unknownCapability',
        message: '规则需要无法识别的功能，已停用。',
        ruleUri: ruleUri,
        digest: digest,
        byteLength: decoded.length,
        preview: preview,
        requiredCapabilities: combined,
        unknownCapabilities: verdict.unknown,
      );
    }
    if (verdict.unsupported.isNotEmpty) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.disabledUnsupportedCapability,
        code: 'unsupportedCapability',
        message: '当前版本不支持这条规则需要的功能，已停用。',
        ruleUri: ruleUri,
        digest: digest,
        byteLength: decoded.length,
        preview: preview,
        requiredCapabilities: combined,
        unsupportedCapabilities: verdict.unsupported,
      );
    }
    if (!compiled.playReady && !combined.contains('webview')) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.rejected,
        code: 'notPlayableDeclaratively',
        message: '缺少可用的分集或播放设置，请联系维护者补全规则。',
        ruleUri: ruleUri,
        digest: digest,
        byteLength: decoded.length,
        preview: preview,
        requiredCapabilities: combined,
      );
    }
    final pending = StreamRepositoryPendingRule._(
      entry: entry,
      ruleUri: ruleUri,
      digest: digest,
      indexDigest: snapshot.indexDigest,
      bytes: decoded,
      document: rule,
      compiled: compiled,
      preview: preview,
    );
    return _result(
      entry,
      StreamRepositoryRuleStatus.pendingConfirmation,
      message: '待确认',
      ruleUri: ruleUri,
      digest: digest,
      byteLength: decoded.length,
      preview: preview,
      requiredCapabilities: combined,
      pending: pending,
    );
  }

  Future<StreamRepositoryFetchResponse> _fetchChecked(
    Uri expectedUri, {
    required int maxBytes,
    required StreamRequestCancellation? cancellation,
  }) async {
    final watch = Stopwatch()..start();
    final accelerated = NetworkAccelerationPolicy(
      VelaNetworkSettingsStore.instance.value,
    ).repository(expectedUri);
    if (accelerated != expectedUri) {
      try {
        final response = await _checkedAttempt(
          accelerated, maxBytes, cancellation, budget: limits.timeout ~/ 2, viaPrefix: true,
        );
        // Some accelerators return an HTML error page with HTTP 200.
        if (response.bodyBytes.isNotEmpty &&
            StreamRepositoryPayloadClassifier.classifyBytes(
              Uint8List.sublistView(response.bodyBytes, 0, response.bodyBytes.length.clamp(0, 512)),
              contentType: _header(response.headers, 'content-type'),
            ) != StreamRepositoryPayloadKind.webPage) {
          return response;
        }
      } on StreamRepositoryException {
        if (cancellation?.isCancelled ?? false) rethrow;
      }
    }
    return _checkedAttempt(expectedUri, maxBytes, cancellation, budget: limits.timeout - watch.elapsed);
  }

  Future<StreamRepositoryFetchResponse> _checkedAttempt(
    Uri expectedUri,
    int maxBytes,
    StreamRequestCancellation? cancellation, {
    required Duration budget,
    bool viaPrefix = false,
  }) async {
    if (budget <= Duration.zero) {
      throw const StreamRepositoryException('timeout', '请求超时');
    }
    final response = await _fetchWithTimeout(
      expectedUri,
      viaPrefix: viaPrefix,
      budget: budget,
      maxBytes: maxBytes,
      cancellation: cancellation,
    );
    final status = response.statusCode;
    if (!response.ok || status < 200 || status >= 300) {
      final code =
          response.failureCode ?? (response.ok ? 'httpError' : 'fetchFailed');
      final detail = switch (code) {
        'tlsError' => 'TLS 安全连接失败，请检查证书和系统时间。',
        'timeout' => '请求超时，请稍后重试。',
        'httpError' => switch (status) {
          404 => '未找到文件，请核对地址。',
          403 => '服务器拒绝访问，请检查读取权限。',
          >= 500 => '服务器异常，请稍后重试。',
          _ => '服务器未能提供文件。',
        },
        _ => response.failureMessage ?? '仓库请求失败',
      };
      final prefix = status > 0 ? 'HTTP $status · ' : '';
      throw StreamRepositoryException(
        code,
        '请求失败：$prefix$detail',
        status > 0 ? status : null,
      );
    }
    final actual = response.uri;
    if (actual == null || !StreamRepositoryLocation.isSameExactUri(expectedUri, actual)) {
      throw const StreamRepositoryException(
        'unsafeRedirect',
        '响应地址越过同域同目录限制',
      );
    }
    if (response.bodyBytes.length > maxBytes) {
      throw const StreamRepositoryException('responseTooLarge', '响应内容超过大小限制');
    }
    return response;
  }

  Future<StreamRepositoryFetchResponse> _fetchWithTimeout(
    Uri uri, {
    required bool viaPrefix,
    required Duration budget,
    required int maxBytes,
    required StreamRequestCancellation? cancellation,
  }) async {
    if (cancellation?.isCancelled ?? false) {
      return StreamRepositoryFetchResponse.failure('cancelled', '请求已取消');
    }
    final token = StreamRequestCancellation();
    final detach = cancellation?.addListener(token.cancel);
    StreamTransport? scoped;
    try {
      // Production binds the transport to the original repository host.
      // Keep that allowlist intact and isolate only the configured prefix.
      var target = fetcher;
      if (viaPrefix && target is StreamTransportRepositoryFetcher &&
          !target.transport.allowedHosts.contains(uri.host)) {
        scoped = StreamTransport(
          allowedHosts: {uri.host},
          timeout: limits.timeout,
          maxResponseBytes: maxBytes,
        );
        target = StreamTransportRepositoryFetcher(scoped);
      }
      return await target
          .fetch(uri, maxBytes: maxBytes, cancellation: token)
          .timeout(
            budget,
            onTimeout: () {
              token.cancel();
              return StreamRepositoryFetchResponse.failure('timeout', '请求超时');
            },
          );
    } on TimeoutException {
      return StreamRepositoryFetchResponse.failure('timeout', '请求超时');
    } on TlsException {
      return StreamRepositoryFetchResponse.failure('tlsError', 'TLS 安全连接失败');
    } catch (_) {
      if (cancellation?.isCancelled ?? false) {
        return StreamRepositoryFetchResponse.failure('cancelled', '请求已取消');
      }
      return StreamRepositoryFetchResponse.failure('unreachable', '无法连接仓库');
    } finally {
      detach?.call();
      scoped?.close();
    }
  }

  Uint8List _decodeBody(
    Uint8List wire,
    Map<String, String> headers,
    int maxBytes,
  ) {
    final encoding = (_header(headers, 'content-encoding') ?? '').trim().toLowerCase();
    if (encoding.isEmpty || encoding == 'identity') {
      if (wire.length > maxBytes) {
        throw const StreamRepositoryException('responseTooLarge', '响应内容超过大小限制');
      }
      return wire;
    }
    if (encoding == 'gzip' || encoding == 'x-gzip') {
      if (wire.length >= 2 && wire[0] == 0x1f && wire[1] == 0x8b) {
        return _boundedDecode(wire, maxBytes, gzip.decoder);
      }
      if (wire.length > maxBytes) {
        throw const StreamRepositoryException('responseTooLarge', '响应内容超过大小限制');
      }
      return wire;
    }
    if (encoding == 'deflate') {
      if (wire.isNotEmpty && _looksLikeText(wire)) {
        if (wire.length > maxBytes) {
          throw const StreamRepositoryException('responseTooLarge', '响应内容超过大小限制');
        }
        return wire;
      }
      return _boundedDecode(wire, maxBytes, zlib.decoder);
    }
    throw const StreamRepositoryException('unsupportedEncoding', '不支持的响应压缩格式');
  }

  Uint8List _boundedDecode(
    Uint8List compressed,
    int maxBytes,
    Converter<List<int>, List<int>> decoder,
  ) {
    final sink = _BoundedBytesSink(maxBytes);
    try {
      final input = decoder.startChunkedConversion(sink);
      const chunkSize = 8192;
      for (var offset = 0; offset < compressed.length; offset += chunkSize) {
        final end = offset + chunkSize < compressed.length
            ? offset + chunkSize
            : compressed.length;
        input.add(Uint8List.sublistView(compressed, offset, end));
      }
      input.close();
      return sink.takeBytes();
    } on StreamRepositoryException {
      rethrow;
    } catch (_) {
      throw const StreamRepositoryException('invalidEncoding', '响应解压失败');
    }
  }

  bool _looksLikeText(Uint8List bytes) {
    var index = 0;
    while (index < bytes.length &&
        (bytes[index] == 0x20 ||
            bytes[index] == 0x09 ||
            bytes[index] == 0x0a ||
            bytes[index] == 0x0d)) {
      index += 1;
    }
    if (index >= bytes.length) return true;
    final first = bytes[index];
    return first == 0x7b ||
        first == 0x5b ||
        first == 0x3c ||
        first == 0x22;
  }

  _RuleCapabilityResult _ruleCapabilities(
    Map<String, Object?> payload,
    StreamRulePreview preview,
  ) {
    final capabilities = <String>[];
    var malformed = false;
    void addDeclaration(Object? raw) {
      if (raw == null) return;
      if (raw is List) {
        if (raw.length > 32) {
          malformed = true;
          return;
        }
        for (final item in raw) {
          if (item is! String) {
            malformed = true;
            continue;
          }
          final normalized = _normalizeCapability(item);
          if (normalized == null) {
            malformed = true;
          } else {
            capabilities.add(normalized);
          }
        }
        return;
      }
      if (raw is Map) {
        if (raw.length > 32) {
          malformed = true;
          return;
        }
        for (final entry in raw.entries) {
          final key = entry.key;
          if (key is! String || entry.value is! bool) {
            malformed = true;
            continue;
          }
          final normalized = _normalizeCapability(key);
          if (normalized == null) {
            malformed = true;
          } else if (entry.value as bool) {
            capabilities.add(normalized);
          }
        }
        return;
      }
      malformed = true;
    }

    for (final key in const <String>[
      'requiredCapabilities',
      'requires',
      'capabilities',
    ]) {
      if (payload.containsKey(key)) addDeclaration(payload[key]);
    }
    if (payload['useNativePlayer'] == true) capabilities.add('nativeplayer');
    if (payload['antiCrawlerEnabled'] == true) capabilities.add('anticrawler');
    if (payload['useWebview'] == true || preview.requiresWebview) {
      capabilities.add('webview');
    }
    if (payload['muliSources'] == true) capabilities.add('mulisources');
    return _RuleCapabilityResult(capabilities, malformed);
  }

  StreamRepositoryRuleResult _result(
    StreamRepositoryEntry entry,
    StreamRepositoryRuleStatus status, {
    String code = '',
    String message = '',
    int? statusCode,
    Uri? ruleUri,
    String? digest,
    int? byteLength,
    StreamRulePreview? preview,
    List<String> requiredCapabilities = const <String>[],
    List<String> unknownCapabilities = const <String>[],
    List<String> unsupportedCapabilities = const <String>[],
    StreamRuleDocument? rule,
    CompiledStreamRule? compiled,
    StreamRepositoryPendingRule? pending,
  }) =>
      StreamRepositoryRuleResult(
        entry: entry,
        status: status,
        code: code,
        message: message,
        statusCode: statusCode,
        ruleUri: ruleUri,
        digest: digest,
        byteLength: byteLength,
        preview: preview,
        requiredCapabilities: List.unmodifiable(requiredCapabilities),
        unknownCapabilities: List.unmodifiable(unknownCapabilities),
        unsupportedCapabilities: List.unmodifiable(unsupportedCapabilities),
        rule: rule,
        compiled: compiled,
        pending: pending,
      );
}

final class _RuleCapabilityResult {
  const _RuleCapabilityResult(this.capabilities, this.malformed);

  final List<String> capabilities;
  final bool malformed;
}

final class _BatchBudget {
  _BatchBudget(this.maxBytes);

  final int maxBytes;
  int used = 0;
  bool exceeded = false;

  bool tryReserve(int bytes) {
    if (exceeded || used + bytes > maxBytes) {
      exceeded = true;
      return false;
    }
    used += bytes;
    return true;
  }
}

final class _BoundedBytesSink implements Sink<List<int>> {
  _BoundedBytesSink(this.maxBytes);

  final int maxBytes;
  final BytesBuilder _builder = BytesBuilder(copy: false);
  int _total = 0;

  @override
  void add(List<int> data) {
    _total += data.length;
    if (_total > maxBytes) {
      throw const StreamRepositoryException('responseTooLarge', '响应解压后超过大小限制');
    }
    _builder.add(data);
  }

  @override
  void close() {}

  Uint8List takeBytes() => _builder.takeBytes();
}

String? _header(Map<String, String> headers, String name) {
  for (final entry in headers.entries) {
    if (entry.key.toLowerCase() == name) return entry.value;
  }
  return null;
}

String? _normalizeCapability(String raw) {
  final normalized = raw.trim().toLowerCase();
  if (!RegExp(r'^[a-z][a-z0-9_.-]{0,63}$').hasMatch(normalized)) {
    return null;
  }
  return normalized;
}

bool _constantTimeEquals(String left, String right) {
  if (left.length != right.length) return false;
  var difference = 0;
  for (var i = 0; i < left.length; i++) {
    difference |= left.codeUnitAt(i) ^ right.codeUnitAt(i);
  }
  return difference == 0;
}
