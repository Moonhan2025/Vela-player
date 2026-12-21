import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'stream_rule_adapter.dart';

enum StreamRuleImportDisposition { added, duplicate, conflict, invalid, unsupported }

final class StreamRulePreview {
  const StreamRulePreview({
    required this.id,
    required this.version,
    required this.name,
    required this.compatible,
    required this.enabled,
    required this.playReady,
    required this.livePlayable,
    required this.requiresWebview,
    required this.stages,
  });

  final String id;
  final String version;
  final String name;
  final bool compatible;
  final bool enabled;
  final bool playReady;
  final bool livePlayable;
  final bool requiresWebview;
  final List<String> stages;

  bool get requiresAdditionalSupport => requiresWebview;

  String get stateLabel {
    if (!compatible) return '不兼容';
    if (requiresWebview) {
      return enabled ? '已启用，需额外支持（WebView）' : '未启用，需额外支持（WebView）';
    }
    if (!enabled) return '未启用';
    if (!playReady) return '已启用，未具备实播条件';
    if (!livePlayable) return '已启用，待实播验证';
    return '可实播';
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'version': version,
        'name': name,
        'compatible': compatible,
        'enabled': enabled,
        'playReady': playReady,
        'livePlayable': livePlayable,
        'requiresWebview': requiresWebview,
        'stages': stages,
      };

  @override
  String toString() =>
      'StreamRulePreview($id, $version, compatible=$compatible, '
      'enabled=$enabled, playReady=$playReady, livePlayable=$livePlayable, '
      'requiresWebview=$requiresWebview)';
}

final class StreamRuleImportEntry {
  const StreamRuleImportEntry({
    required this.disposition,
    required this.diagnostics,
    this.sourceIndex,
    this.ruleIndex,
    this.rule,
    this.compiled,
    this.preview,
  });

  final StreamRuleImportDisposition disposition;
  final List<StreamRuleDiagnostic> diagnostics;
  final int? sourceIndex;
  final int? ruleIndex;
  final StreamRuleDocument? rule;
  final CompiledStreamRule? compiled;
  final StreamRulePreview? preview;

  bool get persisted => disposition == StreamRuleImportDisposition.added;

  bool get requiresWebview => preview?.requiresWebview ?? false;

  Map<String, Object?> toJson() => <String, Object?>{
        'sourceIndex': sourceIndex,
        'ruleIndex': ruleIndex,
        'disposition': disposition.name,
        'diagnostics': diagnostics.map((item) => item.toJson()).toList(),
        if (preview != null) 'preview': preview!.toJson(),
        if (rule != null)
          'rule': <String, Object?>{
            'id': rule!.id,
            'version': rule!.version,
          },
      };

  @override
  String toString() =>
      'StreamRuleImportEntry(${disposition.name}, '
      'source=$sourceIndex, rule=$ruleIndex)';
}

final class StreamRuleImportBatch {
  const StreamRuleImportBatch(this.entries);

  final List<StreamRuleImportEntry> entries;

  List<StreamRuleDocument> get persistedRules => List.unmodifiable(
        entries
            .where((entry) => entry.persisted && entry.rule != null)
            .map((entry) => entry.rule!),
      );

  List<CompiledStreamRule> get persistedCompiled => List.unmodifiable(
        entries
            .where((entry) => entry.persisted && entry.compiled != null)
            .map((entry) => entry.compiled!),
      );

  int count(StreamRuleImportDisposition disposition) =>
      entries.where((entry) => entry.disposition == disposition).length;
}

final class StreamRuleImporter {
  const StreamRuleImporter();

  StreamRuleImportBatch importJson(
    String jsonText, {
    Iterable<Object?> existing = const <Object?>[],
  }) =>
      importFiles(<Object?>[jsonText], existing: existing);

  StreamRuleImportBatch importPayload(
    Object? payload, {
    Iterable<Object?> existing = const <Object?>[],
  }) =>
      importFiles(<Object?>[payload], existing: existing);

  StreamRuleImportBatch importFiles(
    Iterable<Object?> files, {
    Iterable<Object?> existing = const <Object?>[],
  }) {
    final entries = <StreamRuleImportEntry>[];
    final existingIndex = _indexExisting(existing);
    final seen = <String, String>{};
    var sourceIndex = 0;
    for (final file in files) {
      _processSource(file, sourceIndex, existingIndex, seen, entries);
      sourceIndex += 1;
    }
    return StreamRuleImportBatch(List.unmodifiable(entries));
  }

  StreamRuleImportBatch importPersistedJson(
    String jsonText, {
    Iterable<Object?> existing = const <Object?>[],
  }) =>
      importPersistedFiles(<Object?>[jsonText], existing: existing);

  StreamRuleImportBatch importPersisted(
    Object? persisted, {
    Iterable<Object?> existing = const <Object?>[],
  }) =>
      importPersistedFiles(<Object?>[persisted], existing: existing);

  StreamRuleImportBatch importPersistedFiles(
    Iterable<Object?> records, {
    Iterable<Object?> existing = const <Object?>[],
  }) {
    final entries = <StreamRuleImportEntry>[];
    final existingIndex = _indexExisting(existing);
    final seen = <String, String>{};
    var sourceIndex = 0;
    for (final record in records) {
      Object? decoded = record;
      if (record is String) {
        try {
          decoded = jsonDecode(record);
        } catch (_) {
          entries.add(
            _failedEntry(
              sourceIndex: sourceIndex,
              code: 'invalid_json',
              message: '持久化规则 JSON 无效',
            ),
          );
          sourceIndex += 1;
          continue;
        }
      }
      if (decoded is List) {
        for (var index = 0; index < decoded.length; index++) {
          _processPersistedEntry(
            decoded[index],
            sourceIndex,
            index,
            existingIndex,
            seen,
            entries,
          );
        }
      } else {
        _processPersistedEntry(
          decoded,
          sourceIndex,
          null,
          existingIndex,
          seen,
          entries,
        );
      }
      sourceIndex += 1;
    }
    return StreamRuleImportBatch(List.unmodifiable(entries));
  }

  void _processPersistedEntry(
    Object? record,
    int sourceIndex,
    int? ruleIndex,
    Map<String, String> existingIndex,
    Map<String, String> seen,
    List<StreamRuleImportEntry> entries,
  ) {
    if (record is! Map) {
      entries.add(
        _failedEntry(
          sourceIndex: sourceIndex,
          ruleIndex: ruleIndex,
          code: 'invalid_rule',
          message: '持久化规则条目必须为对象',
        ),
      );
      return;
    }
    final map = record;
    if (map.containsKey('rule') && StreamRuleSafety.containsScriptField(map)) {
      entries.add(
        _failedEntry(
          sourceIndex: sourceIndex,
          ruleIndex: ruleIndex,
          code: 'dangerous_field',
          message: '规则包含自定义脚本字段，已拒绝导入',
        ),
      );
      return;
    }
    final schema = map['schema'];
    Object? rulePayload;
    if (schema == 'vela.stream_rule.v1') {
      rulePayload = map['rule'];
    } else if (map.containsKey('rule') && map['rule'] is Map) {
      rulePayload = map['rule'];
    } else {
      rulePayload = map;
    }
    if (rulePayload is! Map) {
      entries.add(
        _failedEntry(
          sourceIndex: sourceIndex,
          ruleIndex: ruleIndex,
          code: 'invalid_rule',
          message: '持久化规则缺少规则体',
        ),
      );
      return;
    }
    entries.add(
      _processRule(rulePayload, sourceIndex, ruleIndex, existingIndex, seen),
    );
  }

  void _processSource(
    Object? source,
    int sourceIndex,
    Map<String, String> existingIndex,
    Map<String, String> seen,
    List<StreamRuleImportEntry> entries,
  ) {
    Object? decoded = source;
    if (source is String) {
      if (utf8.encode(source).length > 256 * 1024) {
        entries.add(
          _failedEntry(
            sourceIndex: sourceIndex,
            code: 'payload_too_large',
            message: '规则文件过大',
          ),
        );
        return;
      }
      try {
        decoded = jsonDecode(source);
      } catch (_) {
        entries.add(
          _failedEntry(
            sourceIndex: sourceIndex,
            code: 'invalid_json',
            message: '规则 JSON 无效',
          ),
        );
        return;
      }
    }
    if (decoded is Map) {
      entries.add(_processRule(decoded, sourceIndex, null, existingIndex, seen));
      return;
    }
    if (decoded is List) {
      if (decoded.isEmpty) {
        entries.add(
          _failedEntry(
            sourceIndex: sourceIndex,
            code: 'empty_batch',
            message: '规则数组为空',
          ),
        );
        return;
      }
      for (var index = 0; index < decoded.length; index++) {
        final item = decoded[index];
        if (item is! Map) {
          entries.add(
            _failedEntry(
              sourceIndex: sourceIndex,
              ruleIndex: index,
              code: 'invalid_rule',
              message: '规则条目必须为对象',
            ),
          );
          continue;
        }
        entries.add(
          _processRule(item, sourceIndex, index, existingIndex, seen),
        );
      }
      return;
    }
    entries.add(
      _failedEntry(
        sourceIndex: sourceIndex,
        code: 'invalid_rule',
        message: '规则必须为对象或对象数组',
      ),
    );
  }

  StreamRuleImportEntry _processRule(
    Map<Object?, Object?> raw,
    int sourceIndex,
    int? ruleIndex,
    Map<String, String> existingIndex,
    Map<String, String> seen,
  ) {
    try {
      final payload = _RuleSanitizer.sanitize(raw);
      final document = _buildDocument(payload);
      final compileResult = const StreamRuleCompiler().compile(document);
      // Keep legacy catalog-only documents readable, never enabled.
      if (compileResult.compiled == null || compileResult.diagnostics.any((d) => d.isError)) {
        final unsupported = compileResult.diagnostics
            .where((item) => item.isError)
            .any((item) => item.code.startsWith('unsupported_'));
        return StreamRuleImportEntry(
          disposition: unsupported
              ? StreamRuleImportDisposition.unsupported
              : StreamRuleImportDisposition.invalid,
          diagnostics: compileResult.diagnostics,
          sourceIndex: sourceIndex,
          ruleIndex: ruleIndex,
          preview: null,
        );
      }
      final compiled = compileResult.compiled!;
      final preview = _previewFor(
        document,
        compiled,
        livePlayable: false,
      );

      final existingVersion = existingIndex[document.id];
      final seenVersion = seen[document.id];
      if (existingVersion != null || seenVersion != null) {
        final previousVersion = existingVersion ?? seenVersion;
        final duplicate = previousVersion == document.version;
        return StreamRuleImportEntry(
          disposition: duplicate
              ? StreamRuleImportDisposition.duplicate
              : StreamRuleImportDisposition.conflict,
          diagnostics: <StreamRuleDiagnostic>[
            StreamRuleDiagnostic(
              code: duplicate ? 'duplicate_rule' : 'conflict_rule',
              message: duplicate ? '规则已存在且内容一致' : '规则标识冲突且内容不同',
            ),
          ],
          sourceIndex: sourceIndex,
          ruleIndex: ruleIndex,
          preview: preview,
        );
      }

      seen[document.id] = document.version;
      return StreamRuleImportEntry(
        disposition: StreamRuleImportDisposition.added,
        diagnostics: compileResult.diagnostics,
        sourceIndex: sourceIndex,
        ruleIndex: ruleIndex,
        rule: document,
        compiled: compiled,
        preview: preview,
      );
    } on _RuleRejection catch (rejection) {
      return _failedEntry(
        sourceIndex: sourceIndex,
        ruleIndex: ruleIndex,
        code: rejection.code,
        message: rejection.message,
      );
    }
  }

  StreamRuleDocument _buildDocument(Map<String, Object?> payload) {
    final rawName = payload['name'] ?? payload['title'];
    if (rawName is! String || rawName.trim().isEmpty) {
      throw const _RuleRejection('invalid_name', '规则名称无效');
    }
    final name = _cleanDisplayName(rawName);
    if (name.isEmpty || name.length > 128) {
      throw const _RuleRejection('invalid_name', '规则名称无效');
    }

    String? baseUrl;
    final rawBaseUrl = payload['baseUrl'] ?? payload['baseURL'] ?? payload['base_url'];
    if (rawBaseUrl != null) {
      if (rawBaseUrl is! String) {
        throw const _RuleRejection('invalid_base_url', '规则基础地址无效');
      }
      final trimmed = rawBaseUrl.trim();
      baseUrl = trimmed.isEmpty ? null : trimmed;
      if (baseUrl != null &&
          (baseUrl.length > StreamRuleUrlGuard.maxUrlLength ||
              baseUrl.contains(RegExp(r'[\x00-\x20\x7f\\<>"]')))) {
        throw const _RuleRejection('invalid_base_url', '规则基础地址无效');
      }
    }

    String? declaredVersion;
    final rawVersion = payload['version'];
    if (rawVersion != null) {
      if (rawVersion is! String && rawVersion is! num) {
        throw const _RuleRejection('invalid_version', '规则版本字段无效');
      }
      final text = rawVersion.toString().trim();
      if (text.isEmpty || text.length > 64) {
        throw const _RuleRejection('invalid_version', '规则版本字段无效');
      }
      declaredVersion = StreamRuleSafety.declaredVersion(text);
    }

    var enabled = false;
    final rawEnabled = StreamRuleSafety.parseSwitch(payload['enabled']);
    if (payload['enabled'] != null && rawEnabled == null) {
      throw const _RuleRejection('invalid_enabled', '启用状态必须为布尔值');
    }
    if (rawEnabled != null) enabled = rawEnabled;

    final description = _optionalText(payload['description'], 512);
    final author = _optionalText(payload['author'], 128);
    final explicitIdRaw = payload['id'] ?? payload['ruleId'];
    final String id;
    if (explicitIdRaw != null) {
      if (explicitIdRaw is! String ||
          !RegExp(r'^[A-Za-z0-9._-]{1,80}$').hasMatch(explicitIdRaw)) {
        throw const _RuleRejection('invalid_id', '规则标识无效');
      }
      id = explicitIdRaw;
    } else {
      final seedSource = '${name.toLowerCase().trim()}|${(baseUrl ?? '').toLowerCase().trim()}';
      final digest = sha256.convert(utf8.encode(seedSource)).toString();
      id = 'rule_${digest.substring(0, 16)}';
    }

    final version = sha256
        .convert(utf8.encode(_canonicalJson(payload)))
        .toString()
        .substring(0, 16);
    final extensions = <String, Object?>{
      for (final entry in payload.entries)
        if (!_knownTopLevelKeys.contains(entry.key))
          entry.key: entry.value,
    };
    return StreamRuleDocument(
      id: id,
      version: version,
      name: name,
      baseUrl: baseUrl,
      declaredVersion: declaredVersion,
      description: description,
      author: author,
      enabled: enabled,
      payload: payload,
      extensions: Map.unmodifiable(extensions),
    );
  }

  StreamRulePreview _previewFor(
    StreamRuleDocument document,
    CompiledStreamRule compiled, {
    required bool livePlayable,
  }) =>
      StreamRulePreview(
        id: document.id,
        version: document.version,
        name: document.name,
        compatible: compiled.compatible,
        enabled: document.enabled && compiled.canResolve,
        playReady: compiled.playReady,
        livePlayable: livePlayable,
        requiresWebview: compiled.requiresWebview,
        stages: List.unmodifiable(
          compiled.stages.keys.map((kind) => kind.key),
        ),
      );

  StreamRuleImportEntry _failedEntry({
    required int sourceIndex,
    required String code,
    required String message,
    int? ruleIndex,
  }) =>
      StreamRuleImportEntry(
        disposition: StreamRuleImportDisposition.invalid,
        diagnostics: <StreamRuleDiagnostic>[
          StreamRuleDiagnostic(code: code, message: message),
        ],
        sourceIndex: sourceIndex,
        ruleIndex: ruleIndex,
        preview: null,
      );

  Map<String, String> _indexExisting(Iterable<Object?> existing) {
    final index = <String, String>{};
    for (final item in existing) {
      if (item is StreamRuleDocument) {
        index.putIfAbsent(item.id, () => item.version);
        continue;
      }
      if (item is! Map) continue;
      try {
        final payload = _RuleSanitizer.sanitize(item);
        final document = _buildDocument(payload);
        index.putIfAbsent(document.id, () => document.version);
      } on _RuleRejection {
        // Invalid existing entries are ignored; they cannot reserve an id.
      }
    }
    return index;
  }

  String? _optionalText(Object? value, int maxLength) {
    if (value == null) return null;
    if (value is! String) {
      throw const _RuleRejection('invalid_field', '文本字段类型无效');
    }
    final cleaned = value.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '').trim();
    if (cleaned.isEmpty) return null;
    if (cleaned.length > maxLength) {
      throw const _RuleRejection('invalid_field', '文本字段过长');
    }
    return cleaned;
  }

  String _cleanDisplayName(String value) => value
      .replaceAll(RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]'), '')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
}

const Set<String> _knownTopLevelKeys = <String>{
  'id',
  'ruleId',
  'name',
  'title',
  'version',
  'baseUrl',
  'base_url',
  'description',
  'author',
  'enabled',
  'search',
  'detail',
  'chapter',
  'chapters',
  'play',
  'requestType',
  'requestFormat',
  'responseType',
  'responseFormat',
  'format',
  'baseURL',
  'api',
  'apiLevel',
  'playMode',
  'playApiConfig',
  'useLegacyParser',
  'adBlocker',
  'type',
  'muliSources',
  'useWebview',
  'useNativePlayer',
  'searchURL',
  'searchList',
  'searchName',
  'searchResult',
  'searchMode',
  'searchApiConfig',
  'chapterMode',
  'chapterRoads',
  'chapterRoadName',
  'chapterRoadsName',
  'chapterResult',
  'chapterApiConfig',
  'userAgent',
};

final class _RuleRejection implements Exception {
  const _RuleRejection(this.code, this.message);

  final String code;
  final String message;
}

final class _RuleSanitizer {
  static const int _maxDepth = 32;
  static const int _maxNodes = 10000;
  static const int _maxStringLength = 65536;

  static Map<String, Object?> sanitize(Map<Object?, Object?> raw) {
    var nodes = 0;
    Object? clone(
      Object? value,
      int depth, {
      required bool headerContext,
      bool antiCrawlerConfig = false,
    }) {
      if (depth > _maxDepth) {
        throw const _RuleRejection('payload_too_deep', '规则嵌套过深');
      }
      nodes += 1;
      if (nodes > _maxNodes) {
        throw const _RuleRejection('payload_too_large', '规则节点过多');
      }
      if (value == null || value is bool || value is num) {
        if (value is num && !value.isFinite) {
          throw const _RuleRejection('invalid_rule', '规则包含非法数值');
        }
        return value;
      }
      if (value is String) {
        if (value.length > _maxStringLength) {
          throw const _RuleRejection('invalid_field', '规则字段过长');
        }
        if (StreamRuleSafety.containsSecretValue(
          value,
          headerContext: headerContext,
        )) {
          throw const _RuleRejection(
            'secret_field',
            '规则包含敏感信息，已拒绝导入',
          );
        }
        if (StreamRuleSafety.containsDangerousValue(value)) {
          throw const _RuleRejection(
            'dangerous_value',
            '规则包含危险内容，已拒绝导入',
          );
        }
        return value;
      }
      if (value is List) {
        return List<Object?>.unmodifiable(<Object?>[
          for (final item in value)
            clone(
              item,
              depth + 1,
              headerContext: headerContext,
              antiCrawlerConfig: antiCrawlerConfig,
            ),
        ]);
      }
      if (value is Map) {
        final result = <String, Object?>{};
        for (final entry in value.entries) {
          final key = entry.key;
          if (key is! String) {
            throw const _RuleRejection('invalid_rule', '规则字段名必须为字符串');
          }
          if (key.length > 128) {
            throw const _RuleRejection('invalid_field', '规则字段名过长');
          }
          if (StreamRuleSafety.isSensitiveKey(key)) {
            throw const _RuleRejection(
              'secret_field',
              '规则包含敏感字段，已拒绝导入',
            );
          }
          if (StreamRuleSafety.isDangerousKey(key) &&
              !(antiCrawlerConfig &&
                  StreamRuleSafety.isAntiCrawlerDeclarativeKey(key))) {
            throw const _RuleRejection(
              'dangerous_field',
              '规则包含危险执行字段，已拒绝导入',
            );
          }
          final lowerKey = key.toLowerCase();
          final childHeaderContext = headerContext ||
              lowerKey == 'headers' ||
              lowerKey == 'header';
          result[key] = clone(
            entry.value,
            depth + 1,
            headerContext: childHeaderContext,
            antiCrawlerConfig: lowerKey == 'anticrawlerconfig',
          );
        }
        return Map<String, Object?>.unmodifiable(result);
      }
      throw const _RuleRejection('invalid_rule', '规则包含不支持的数据类型');
    }

    final result = clone(raw, 1, headerContext: false);
    final payload = result as Map<String, Object?>;
    if (utf8.encode(_canonicalJson(payload)).length > 256 * 1024) {
      throw const _RuleRejection('payload_too_large', '规则内容过大');
    }
    return payload;
  }
}

String _canonicalJson(Object? value) {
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
