import 'dart:convert';

import '../stream_rule_adapter.dart';

import 'models.dart';
import 'safety.dart';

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
    checkCancellation(cancellation);
    final key = entry.key;
    if (key is! String || key.isEmpty || key.length > 128) {
      reasons.add(StreamSourceShareIssueCode.invalidFieldType);
      continue;
    }
    final keyReasons = classifyKey(key);
    if (isQuery && isSensitiveQueryKey(key)) {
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
      scanPlainString(valueItem, reasons);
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
  checkCancellation(cancellation);
  if (value == null || value is bool) return value;
  if (value is String) {
    scanPlainString(value, reasons);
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
      final keyReasons = classifyKey(key);
      if (keyReasons.isNotEmpty) {
        reasons.addAll(keyReasons);
        continue;
      }
      result[key] = _sanitizeBodyTemplate(entry.value, reasons, cancellation);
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
  final allowed = episodePage ? episodePageFields : requestFields;
  final result = <String, Object?>{};
  for (final entry in value.entries) {
    checkCancellation(cancellation);
    final key = entry.key;
    if (key is! String) {
      reasons.add(StreamSourceShareIssueCode.invalidFieldType);
      continue;
    }
    if (!allowed.contains(key)) {
      final classified = classifyKey(key);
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
          scanUrlValue(fieldValue, reasons);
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
        result[key] = _sanitizeBodyTemplate(fieldValue, reasons, cancellation);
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
    checkCancellation(cancellation);
    final key = entry.key;
    if (key is! String) {
      reasons.add(StreamSourceShareIssueCode.invalidFieldType);
      continue;
    }
    if (!searchApiConfigFields.contains(key)) {
      final classified = classifyKey(key);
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
          scanUrlValue(fieldValue, reasons, allowEmpty: true);
          result[key] = fieldValue;
        }
        break;
      case 'listPath':
      case 'namePath':
      case 'sourcePath':
        if (fieldValue is! String) {
          reasons.add(StreamSourceShareIssueCode.invalidFieldType);
        } else {
          scanPlainString(fieldValue, reasons);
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
    checkCancellation(cancellation);
    final key = entry.key;
    if (key is! String) {
      reasons.add(StreamSourceShareIssueCode.invalidFieldType);
      continue;
    }
    if (!chapterApiConfigFields.contains(key)) {
      final classified = classifyKey(key);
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
          scanPlainString(fieldValue, reasons);
          result[key] = fieldValue;
        }
        break;
      default:
        if (fieldValue is! String) {
          reasons.add(StreamSourceShareIssueCode.invalidFieldType);
        } else {
          scanPlainString(fieldValue, reasons);
          result[key] = fieldValue;
        }
        break;
    }
  }
  return result;
}

final class SanitizeOutcome {
  const SanitizeOutcome({
    this.content,
    this.reasons = const <StreamSourceShareIssueCode>[],
  });

  final Map<String, Object?>? content;
  final List<StreamSourceShareIssueCode> reasons;
}

SanitizeOutcome sanitizeRuleContent(
  Object? raw, {
  required String expectedName,
  required String expectedVersion,
  required int maxDepth,
  required int maxNodes,
  required int maxContentBytes,
  required StreamSourceShareCancellation? cancellation,
}) {
  final reasons = <StreamSourceShareIssueCode>{};
  checkCancellation(cancellation);
  Object? value = raw;
  if (raw is StreamRuleDocument) value = raw.payload;
  if (value is! Map) {
    return const SanitizeOutcome(
      reasons: <StreamSourceShareIssueCode>[
        StreamSourceShareIssueCode.invalidRule,
      ],
    );
  }
  prescanLimits(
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
    return SanitizeOutcome(reasons: reasons.toList(growable: false));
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
    return SanitizeOutcome(reasons: reasons.toList(growable: false));
  }
  final result = <String, Object?>{};
  for (final entry in value.entries) {
    checkCancellation(cancellation);
    final key = entry.key;
    if (key is! String) {
      reasons.add(StreamSourceShareIssueCode.invalidFieldType);
      continue;
    }
    if (!topLevelRuleFields.contains(key)) {
      final classified = classifyKey(key);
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
          if (isUrlField(key)) {
            scanUrlValue(fieldValue, reasons);
          } else {
            scanPlainString(fieldValue, reasons);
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
    return SanitizeOutcome(reasons: reasons.toList(growable: false));
  }
  return SanitizeOutcome(content: result);
}
