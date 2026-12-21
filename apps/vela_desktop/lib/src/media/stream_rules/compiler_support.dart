import 'dart:convert';

import 'diagnostics.dart';
import 'models.dart';
import 'safety.dart';
import 'selectors.dart';
import 'templates.dart';
import 'xpath_parser.dart';

abstract class RuleCompilation {
  RuleCompilation(this.document);

  final StreamRuleDocument document;
  final List<StreamRuleDiagnostic> diagnostics = <StreamRuleDiagnostic>[];

  Map<String, Object?> get payload => document.payload;

  bool mergeHeaders(Map<String, String> headers, Object? rawHeaders) {
    if (rawHeaders != null) {
      if (rawHeaders is! Map) {
        reportError('invalid_field', '请求头必须为对象');
        return false;
      }
      final map = castMap(rawHeaders);
      if (map.length > 24) {
        reportError('too_many_headers', '请求头数量超限');
        return false;
      }
      for (final entry in map.entries) {
        if (entry.value is! String) {
          reportError('invalid_header', '请求头名称和值必须为字符串');
          return false;
        }
        final name = entry.key;
        final value = entry.value as String;
        if (StreamRuleSafety.isSensitiveKey(name) ||
            StreamRuleSafety.containsSecretValue(value, headerContext: true)) {
          reportError('secret_field', '规则包含敏感请求头，已拒绝导入');
          return false;
        }
        if (StreamRuleSafety.isDangerousKey(name) ||
            StreamRuleSafety.containsDangerousValue(value)) {
          reportError('dangerous_field', '规则包含危险字段，已拒绝导入');
          return false;
        }
        try {
          StreamRuleSafety.validateHeader(name, value);
        } on StreamRuleFormatException catch (error) {
          reportError(error.code, '请求头不安全');
          return false;
        }
        final lower = name.toLowerCase();
        headers.removeWhere((key, _) => key.toLowerCase() == lower);
        headers[name] = value;
      }
    }

    if (headers.length > 24) {
      reportError('too_many_headers', '请求头数量超限');
      return false;
    }
    return true;
  }

  bool validateUrlTemplate(String template, Uri? baseUri) {
    if (template.length > StreamRuleUrlGuard.maxUrlLength ||
        RegExp(r'[\x00-\x20\x7f\\<>"]').hasMatch(template)) {
      reportError('unsafe_url', '请求地址模板非法');
      return false;
    }
    if (StreamRuleSafety.containsDangerousValue(template) ||
        StreamRuleSafety.containsSecretValue(template)) {
      reportError('dangerous_value', '请求地址模板包含受限内容');
      return false;
    }
    final hasPlaceholder = templatePattern.hasMatch(template);
    final schemeMatch = RegExp(r'^([A-Za-z][A-Za-z0-9+.-]*):')
        .firstMatch(template);
    if (schemeMatch != null) {
      final scheme = schemeMatch.group(1)!.toLowerCase();
      if (scheme != 'http' && scheme != 'https') {
        reportError('unsafe_url', '仅允许 HTTP 或 HTTPS 地址');
        return false;
      }
    } else if (!hasPlaceholder &&
        (template.startsWith('//') || template.startsWith('/'))) {
      if (baseUri == null) {
        reportError('missing_base_url', '相对地址需要基础地址');
        return false;
      }
    } else if (!hasPlaceholder && baseUri == null) {
      reportError('missing_base_url', '相对地址需要基础地址');
      return false;
    }
    if (!hasPlaceholder) {
      try {
        StreamRuleUrlGuard.resolveUrl(template, baseUri: baseUri);
      } on StreamRuleFormatException {
        reportError('unsafe_url', '请求地址不安全');
        return false;
      }
    }
    return true;
  }

  bool? parseFormBodyType(String? raw) {
    if (raw == null || raw.trim().isEmpty) return false;
    switch (raw.trim().toLowerCase()) {
      case 'application/json':
      case 'json':
        return false;
      case 'form':
      case 'urlencoded':
      case 'form-urlencoded':
      case 'application/x-www-form-urlencoded':
        return true;
      default:
        reportError('unsupported_body_type', '不支持的请求体类型');
        return null;
    }
  }

  bool validateBodyTemplate(Object? body) {
    if (body is! String &&
        body is! Map &&
        body is! List &&
        body is! num &&
        body is! bool) {
      reportError('invalid_field', '请求体模板类型无效');
      return false;
    }
    final depth = _jsonDepth(body);
    if (depth > 16) {
      reportError('body_too_deep', '请求体模板嵌套过深');
      return false;
    }
    final encoded = body is String ? body : jsonEncode(body);
    if (utf8.encode(encoded).length > 64 * 1024) {
      reportError('body_too_large', '请求体模板过大');
      return false;
    }
    return true;
  }

  int _jsonDepth(Object? value) {
    var maxDepth = 0;
    void visit(Object? current, int depth) {
      if (depth > maxDepth) maxDepth = depth;
      if (current is Map) {
        for (final entry in current.entries) {
          visit(entry.value, depth + 1);
        }
      } else if (current is List) {
        for (final item in current) {
          visit(item, depth + 1);
        }
      }
    }

    visit(value, 1);
    return maxDepth;
  }

  StreamRuleFieldPlan? compileSelector(
    String raw,
    StreamRuleResponseFormat format,
  ) {
    final source = raw.trim();
    try {
      return parseFieldPlan(source, format);
    } on SelectorSyntaxException {
      reportError('unsupported_selector', '不支持的选择器表达式');
      return null;
    }
  }

  void reportError(String code, String message) {
    diagnostics.add(StreamRuleDiagnostic(code: code, message: message));
  }
}

Map<String, Object?> castMap(Object? value) {
  if (value is! Map) return const <String, Object?>{};
  final result = <String, Object?>{};
  for (final entry in value.entries) {
    if (entry.key is String) {
      result[entry.key as String] = entry.value;
    }
  }
  return result;
}

String? firstString(List<Map<String, Object?>?> maps, List<String> keys) {
  for (final map in maps) {
    if (map == null) continue;
    for (final key in keys) {
      final value = map[key];
      if (value is String && value.trim().isNotEmpty) return value.trim();
    }
  }
  return null;
}
