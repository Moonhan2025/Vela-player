import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';
// ignore: implementation_imports
import 'package:vela_core/src/library/series_guide.dart';

enum SeriesExceptionReadFailure {
  missingFile,
  tooLarge,
  invalidEncoding,
  invalidJson,
  unsupportedSchema,
  invalidFields,
  validationFailed,
}

@immutable
final class SeriesExceptionReadResult {
  SeriesExceptionReadResult._({
    required this.document,
    required this.failure,
    required this.message,
    required Iterable<SeriesGuideIssue> issues,
    required this.reviewSource,
    required this.reviewedAt,
  }) : issues = List.unmodifiable(issues);

  final SeriesGuideDocument? document;
  final SeriesExceptionReadFailure? failure;
  final String message;
  final List<SeriesGuideIssue> issues;
  final String? reviewSource;
  final DateTime? reviewedAt;

  bool get isUsable => document != null;
  bool get fallsBackToWorkList => document == null;
}

final class SeriesExceptionReader {
  const SeriesExceptionReader({this.maxBytes = 256 * 1024});

  static const int schemaVersion = 1;
  static const Set<String> _payloadKeys = <String>{
    'version',
    'reviewSource',
    'reviewedAt',
    'works',
    'segments',
    'routes',
    'relations',
    'exceptions',
  };
  static final RegExp _reviewedAtPattern = RegExp(
    r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?Z$',
  );
  static final RegExp _controlCharacters = RegExp(
    r'[\u0000-\u001F\u007F]',
  );

  final int maxBytes;

  Future<SeriesExceptionReadResult> readFile(
    File file, {
    int? previousVersion,
  }) async {
    if (maxBytes <= 0) return _tooLarge();
    RandomAccessFile? handle;
    try {
      handle = await file.open(mode: FileMode.read);
      final builder = BytesBuilder(copy: false);
      const chunkSize = 64 * 1024;
      while (true) {
        final remaining = maxBytes - builder.length;
        final readSize = remaining >= chunkSize ? chunkSize : remaining + 1;
        final chunk = await handle.read(readSize);
        if (chunk.isEmpty) break;
        builder.add(chunk);
        if (builder.length > maxBytes) return _tooLarge();
      }
      return readBytes(
        builder.takeBytes(),
        previousVersion: previousVersion,
      );
    } on FileSystemException {
      return _missingFile();
    } finally {
      if (handle != null) {
        try {
          await handle.close();
        } on FileSystemException {
          // A failed close must not discard an already-decided result.
        }
      }
    }
  }

  SeriesExceptionReadResult readBytes(
    List<int> bytes, {
    int? previousVersion,
  }) {
    if (maxBytes <= 0 || bytes.length > maxBytes) return _tooLarge();
    final String raw;
    try {
      raw = utf8.decode(bytes);
    } on FormatException {
      return _fallback(
        SeriesExceptionReadFailure.invalidEncoding,
        '例外文档编码无效，已退回作品列表。',
      );
    }
    return readString(raw, previousVersion: previousVersion);
  }

  SeriesExceptionReadResult readString(
    String raw, {
    int? previousVersion,
  }) {
    if (maxBytes <= 0 || utf8.encode(raw).length > maxBytes) {
      return _tooLarge();
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return _fallback(
        SeriesExceptionReadFailure.invalidJson,
        '例外文档 JSON 无效，已退回作品列表。',
      );
    }

    try {
      final root = _expectMap(decoded, '根文档');
      _expectExactKeys(
        root,
        const <String>{'schemaVersion', 'payload'},
        '根文档',
      );
      final schema = root['schemaVersion'];
      if (schema is! int) {
        throw const _FieldException('字段 schemaVersion 必须为整数');
      }
      if (schema != schemaVersion) {
        return _fallback(
          SeriesExceptionReadFailure.unsupportedSchema,
          '例外文档版本不受支持，已退回作品列表。',
        );
      }

      final payload = _expectMap(root['payload'], 'payload');
      _expectAllowedKeys(payload, _payloadKeys, 'payload');
      final version = payload['version'];
      if (version is! int || version <= 0) {
        throw const _FieldException('字段 version 必须为正整数');
      }
      final reviewSourceRaw = payload['reviewSource'];
      if (reviewSourceRaw is! String) {
        throw const _FieldException('字段 reviewSource 必须为字符串');
      }
      final reviewSource = reviewSourceRaw.trim();
      if (reviewSource.isEmpty ||
          reviewSource.length > 120 ||
          _controlCharacters.hasMatch(reviewSource)) {
        throw const _FieldException('字段 reviewSource 必须为有效的审核来源');
      }
      final reviewedAtRaw = payload['reviewedAt'];
      if (reviewedAtRaw is! String ||
          !_reviewedAtPattern.hasMatch(reviewedAtRaw)) {
        throw const _FieldException('字段 reviewedAt 必须为 UTC 时间');
      }
      final reviewedAt = DateTime.tryParse(reviewedAtRaw);
      if (reviewedAt == null || !reviewedAt.isUtc) {
        throw const _FieldException('字段 reviewedAt 必须为 UTC 时间');
      }

      final document = SeriesGuideDocument(
        version: version,
        works: _parseList(payload, 'works', _parseWork),
        segments: _parseList(payload, 'segments', _parseSegment),
        routes: _parseList(payload, 'routes', _parseRoute),
        relations: _parseList(payload, 'relations', _parseRelation),
        exceptions: _parseList(payload, 'exceptions', _parseException),
      );
      final validation = validateSeriesGuide(
        document,
        previousVersion: previousVersion,
      );
      if (!validation.isValid) {
        return SeriesExceptionReadResult._(
          document: null,
          failure: SeriesExceptionReadFailure.validationFailed,
          message: '例外文档存在冲突或无效数据，已退回作品列表。',
          issues: validation.issues,
          reviewSource: reviewSource,
          reviewedAt: reviewedAt,
        );
      }
      return SeriesExceptionReadResult._(
        document: document,
        failure: null,
        message: '',
        issues: const <SeriesGuideIssue>[],
        reviewSource: reviewSource,
        reviewedAt: reviewedAt,
      );
    } on _FieldException catch (error) {
      return _fallback(
        SeriesExceptionReadFailure.invalidFields,
        '例外文档字段无效：${error.message}，已退回作品列表。',
      );
    } on ArgumentError catch (error) {
      return _fallback(
        SeriesExceptionReadFailure.invalidFields,
        '例外文档字段无效：${error.message ?? '数据不完整'}，已退回作品列表。',
      );
    }
  }

  SeriesGuideWork _parseWork(Object? raw, String path) {
    final map = _expectMap(raw, path);
    _expectAllowedKeys(
      map,
      const <String>{
        'id',
        'title',
        'subSeriesId',
        'seriesId',
        'externalIds',
        'order',
      },
      path,
    );
    _validateExternalIds(map['externalIds'], '$path.externalIds');
    return SeriesGuideWork(
      id: _requireString(map, 'id', path),
      title: _requireString(map, 'title', path),
      subSeriesId: _optionalString(map, 'subSeriesId', path),
      seriesId: _optionalString(map, 'seriesId', path),
      order: _optionalInt(map, 'order', path),
    );
  }

  SeriesGuideSegment _parseSegment(Object? raw, String path) {
    final map = _expectMap(raw, path);
    _expectAllowedKeys(
      map,
      const <String>{
        'id',
        'workId',
        'episode',
        'chapter',
        'kind',
        'optional',
        'order',
        'stream',
      },
      path,
    );
    final episodeMap = _expectMap(map['episode'], '$path.episode');
    _expectExactKeys(
      episodeMap,
      const <String>{'resolvedSeriesId', 'episodeKey'},
      '$path.episode',
    );
    final episode = LogicalEpisodeKey(
      _requireString(episodeMap, 'resolvedSeriesId', '$path.episode'),
      _requireString(episodeMap, 'episodeKey', '$path.episode'),
    );
    final chapter = map['chapter'] == null
        ? null
        : _parseChapter(map['chapter'], '$path.chapter');
    final kind = map.containsKey('kind')
        ? _requireEnum(
            map['kind'],
            SeriesGuideSegmentKind.values,
            '$path.kind',
          )
        : SeriesGuideSegmentKind.episode;
    final stream = map['stream'] == null
        ? null
        : _parseStream(map['stream'], episode, '$path.stream');
    return SeriesGuideSegment(
      id: _requireString(map, 'id', path),
      workId: _requireString(map, 'workId', path),
      episode: episode,
      chapter: chapter,
      kind: kind,
      optional: _optionalBool(map, 'optional', path),
      order: _optionalInt(map, 'order', path),
      stream: stream,
    );
  }

  MediaChapter _parseChapter(Object? raw, String path) {
    final map = _expectMap(raw, path);
    _expectAllowedKeys(
      map,
      const <String>{'index', 'title', 'startMs', 'endMs'},
      path,
    );
    final index = _requireNonNegativeInt(map, 'index', path);
    final startMs = _requireNonNegativeInt(map, 'startMs', path);
    final endMs = map.containsKey('endMs') && map['endMs'] != null
        ? _requireNonNegativeInt(map, 'endMs', path)
        : null;
    if (endMs != null && endMs < startMs) {
      throw _FieldException('$path.endMs 不能小于 startMs');
    }
    return MediaChapter(
      index: index,
      title: _requireString(map, 'title', path),
      start: Duration(milliseconds: startMs),
      end: endMs == null ? null : Duration(milliseconds: endMs),
    );
  }

  StreamIdentity _parseStream(
    Object? raw,
    LogicalEpisodeKey episode,
    String path,
  ) {
    final map = _expectMap(raw, path);
    _expectAllowedKeys(
      map,
      const <String>{
        'endpointId',
        'providerItemId',
        'assetRevision',
        'bindingRevision',
        'part',
        'conflicted',
        'revoked',
      },
      path,
    );
    return StreamIdentity(
      episode: episode,
      sourceKey: (
        endpointId: _requireString(map, 'endpointId', path),
        providerItemId: _requireString(map, 'providerItemId', path),
      ),
      assetRevision: _optionalString(map, 'assetRevision', path),
      bindingRevision: _optionalString(map, 'bindingRevision', path),
      part: _optionalString(map, 'part', path),
      conflicted: _optionalBool(map, 'conflicted', path),
      revoked: _optionalBool(map, 'revoked', path),
    );
  }

  SeriesGuideRoute _parseRoute(Object? raw, String path) {
    final map = _expectMap(raw, path);
    _expectAllowedKeys(
      map,
      const <String>{'id', 'scope', 'segmentIds', 'kind', 'title'},
      path,
    );
    final scopeMap = _expectMap(map['scope'], '$path.scope');
    _expectExactKeys(
      scopeMap,
      const <String>{'kind', 'id'},
      '$path.scope',
    );
    final scope = SeriesGuideScope(
      _requireEnum(
        scopeMap['kind'],
        SeriesGuideScopeKind.values,
        '$path.scope.kind',
      ),
      _requireString(scopeMap, 'id', '$path.scope'),
    );
    final kind = map.containsKey('kind')
        ? _requireEnum(map['kind'], SeriesGuideRouteKind.values, '$path.kind')
        : SeriesGuideRouteKind.main;
    return SeriesGuideRoute(
      id: _requireString(map, 'id', path),
      scope: scope,
      segmentIds: _requireStringList(map, 'segmentIds', path),
      kind: kind,
      title: _optionalString(map, 'title', path),
    );
  }

  SeriesGuideRelation _parseRelation(Object? raw, String path) {
    final map = _expectMap(raw, path);
    _expectAllowedKeys(
      map,
      const <String>{'fromWorkId', 'toWorkId', 'kind'},
      path,
    );
    return SeriesGuideRelation(
      fromWorkId: _requireString(map, 'fromWorkId', path),
      toWorkId: _requireString(map, 'toWorkId', path),
      kind: _requireEnum(
        map['kind'],
        SeriesGuideRelationKind.values,
        '$path.kind',
      ),
    );
  }

  SeriesGuideException _parseException(Object? raw, String path) {
    final map = _expectMap(raw, path);
    _expectAllowedKeys(
      map,
      const <String>{'id', 'segmentId', 'kind'},
      path,
    );
    return SeriesGuideException(
      id: _requireString(map, 'id', path),
      segmentId: _requireString(map, 'segmentId', path),
      kind: _requireEnum(
        map['kind'],
        SeriesGuideExceptionKind.values,
        '$path.kind',
      ),
    );
  }

  List<T> _parseList<T>(
    Map<String, Object?> map,
    String key,
    T Function(Object? raw, String path) parse,
  ) {
    if (!map.containsKey(key)) return <T>[];
    final raw = map[key];
    if (raw is! List<Object?>) {
      throw _FieldException('字段 $key 必须为数组');
    }
    final result = <T>[];
    for (var index = 0; index < raw.length; index++) {
      result.add(parse(raw[index], '$key[$index]'));
    }
    return result;
  }

  Map<String, Object?> _expectMap(Object? raw, String path) {
    if (raw is! Map<String, Object?>) {
      throw _FieldException('$path 必须为对象');
    }
    return raw;
  }

  void _validateExternalIds(Object? raw, String path) {
    if (raw == null) return;
    final map = _expectMap(raw, path);
    for (final entry in map.entries) {
      if (entry.key.trim().isEmpty) {
        throw _FieldException('$path 存在空外部标识键');
      }
      final value = entry.value;
      if (value is! String || value.trim().isEmpty) {
        throw _FieldException('$path.${entry.key} 必须为非空字符串');
      }
    }
  }

  void _expectExactKeys(
    Map<String, Object?> map,
    Set<String> keys,
    String path,
  ) {
    _expectAllowedKeys(map, keys, path);
    for (final key in keys) {
      if (!map.containsKey(key)) {
        throw _FieldException('$path 缺少字段：$key');
      }
    }
  }

  void _expectAllowedKeys(
    Map<String, Object?> map,
    Set<String> allowed,
    String path,
  ) {
    for (final key in map.keys) {
      if (!allowed.contains(key)) {
        throw _FieldException('$path 存在未知字段：$key');
      }
    }
  }

  String _requireString(Map<String, Object?> map, String key, String path) {
    final value = map[key];
    if (value is! String || value.trim().isEmpty) {
      throw _FieldException('$path.$key 必须为非空字符串');
    }
    return value;
  }

  String? _optionalString(
    Map<String, Object?> map,
    String key,
    String path,
  ) {
    if (!map.containsKey(key) || map[key] == null) return null;
    final value = map[key];
    if (value is! String || value.trim().isEmpty) {
      throw _FieldException('$path.$key 必须为非空字符串');
    }
    return value;
  }

  int _optionalInt(Map<String, Object?> map, String key, String path) {
    if (!map.containsKey(key) || map[key] == null) return 0;
    final value = map[key];
    if (value is! int) {
      throw _FieldException('$path.$key 必须为整数');
    }
    return value;
  }

  int _requireNonNegativeInt(
    Map<String, Object?> map,
    String key,
    String path,
  ) {
    final value = map[key];
    if (value is! int || value < 0) {
      throw _FieldException('$path.$key 必须为非负整数');
    }
    return value;
  }

  bool _optionalBool(Map<String, Object?> map, String key, String path) {
    if (!map.containsKey(key) || map[key] == null) return false;
    final value = map[key];
    if (value is! bool) {
      throw _FieldException('$path.$key 必须为布尔值');
    }
    return value;
  }

  List<String> _requireStringList(
    Map<String, Object?> map,
    String key,
    String path,
  ) {
    final value = map[key];
    if (value is! List<Object?>) {
      throw _FieldException('$path.$key 必须为数组');
    }
    final result = <String>[];
    for (var index = 0; index < value.length; index++) {
      final item = value[index];
      if (item is! String || item.trim().isEmpty) {
        throw _FieldException('$path.$key[$index] 必须为非空字符串');
      }
      result.add(item);
    }
    return result;
  }

  T _requireEnum<T extends Enum>(
    Object? raw,
    List<T> values,
    String path,
  ) {
    if (raw is! String) {
      throw _FieldException('$path 必须为字符串枚举');
    }
    for (final value in values) {
      if (value.name == raw) return value;
    }
    throw _FieldException('$path 枚举值无效');
  }

  SeriesExceptionReadResult _missingFile() => _fallback(
    SeriesExceptionReadFailure.missingFile,
    '未找到本地例外文档，已退回作品列表。',
  );

  SeriesExceptionReadResult _tooLarge() => _fallback(
    SeriesExceptionReadFailure.tooLarge,
    '例外文档超过体积上限，已退回作品列表。',
  );

  SeriesExceptionReadResult _fallback(
    SeriesExceptionReadFailure failure,
    String message,
  ) => SeriesExceptionReadResult._(
    document: null,
    failure: failure,
    message: message,
    issues: const <SeriesGuideIssue>[],
    reviewSource: null,
    reviewedAt: null,
  );
}

final class _FieldException implements Exception {
  const _FieldException(this.message);

  final String message;

  @override
  String toString() => message;
}
