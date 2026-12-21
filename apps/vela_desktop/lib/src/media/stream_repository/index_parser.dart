import 'dart:convert';

import '../stream_rule_adapter.dart';
import '../stream_rule_import.dart';
import 'capability_guard.dart';
import 'location.dart';
import 'payload_classifier.dart';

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
    this.reference,
    this.author,
    this.lastUpdate,
  });

  final String collection;
  final int sourceOrder;
  final String name;
  final String version;
  final bool useNativePlayer;
  final bool antiCrawlerEnabled;
  final String? reference;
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
    if (reference != null) 'path': reference,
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
    _checkEnvelope(decoded);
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
        if (name is String && StreamRuleSafety.isScriptKey(name)) {
          throw const StreamRepositoryException('dangerousMetadata', '索引集合包含自定义脚本字段');
        }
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
        _checkEnvelope(item);
        final name = item['name'];
        if (name is! String || !_isSafeCollectionName(name)) {
          throw const StreamRepositoryException('invalidCollection', '索引集合名称无效');
        }
        if (!seen.add(name)) {
          throw const StreamRepositoryException('invalidCollection', '索引集合名称重复');
        }
        final items =
            item['rules'] ??
            item['sources'] ??
            item['data'] ??
            item['items'] ??
            item['entries'];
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
    final items =
        decoded['rules'] ??
        decoded['sources'] ??
        decoded['data'] ??
        decoded['items'] ??
        decoded['entries'];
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

  void _checkEnvelope(Map<dynamic, dynamic> map) {
    final selected = [
      'collections',
      'rules',
      'sources',
      'data',
      'items',
      'entries',
    ].where((k) => map[k] != null).firstOrNull;
    for (final e in map.entries) {
      if (StreamRuleSafety.isScriptKey(e.key.toString()) ||
          (e.key != selected &&
              StreamRuleSafety.containsScriptField(e.value))) {
        throw const StreamRepositoryException(
          'dangerousMetadata',
          '索引包含自定义脚本字段',
        );
      }
    }
    if (!StreamRuleSafety.validApiLevels(map)) {
      throw const StreamRepositoryException('invalidApiLevel', '索引 API 级别无效');
    }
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
    if (StreamRuleSafety.containsScriptField(raw)) {
      throw const _InvalidRepositoryEntry('dangerousMetadata', '索引条目包含自定义脚本字段');
    }
    if (!StreamRuleSafety.validApiLevels(raw)) {
      throw const _InvalidRepositoryEntry('invalidApiLevel', '规则 API 级别无效');
    }
    String? reference;
    for (final key in ['url', 'file', 'path']) {
      if (!raw.containsKey(key)) continue;
      final value = raw[key];
      if (value is! String ||
          !StreamRepositoryLocation.isRuleReference(value) ||
          (reference != null && reference != value)) {
        throw const _InvalidRepositoryEntry('pathNotAllowed', '规则路径无效或冲突');
      }
      reference = value;
    }
    const knownKeys = <String>{
      'url',
      'file',
      'path',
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
      reference: reference,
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
    return StreamRuleSafety.declaredVersion(text);
  }

  bool _parseBoolField(Map<dynamic, dynamic> raw, String key) {
    if (!raw.containsKey(key)) return false;
    final value = StreamRuleSafety.parseSwitch(raw[key]);
    if (value == null) {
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
        final normalized = normalizeRepositoryCapability(item);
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
        if (key is! String || StreamRuleSafety.parseSwitch(entry.value) == null) {
          throw const _InvalidRepositoryEntry('invalidCapability', '能力声明无效');
        }
        final normalized = normalizeRepositoryCapability(key);
        if (normalized == null) {
          throw const _InvalidRepositoryEntry('invalidCapability', '能力声明无效');
        }
        if (StreamRuleSafety.parseSwitch(entry.value)!) result.add(normalized);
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
      for (final key in ['items', 'entries', 'rules', 'sources', 'data']) {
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
        hasRepositoryHtmlStart(trimmed)) {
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
    final kind = classifyDecodedRepositoryPayload(decoded);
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
