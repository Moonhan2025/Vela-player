import 'dart:convert';

import 'diagnostics.dart';

final RegExp templatePattern = RegExp(
  r'\{\{\s*([A-Za-z_][A-Za-z0-9_]*)\s*\}\}|\{([A-Za-z_][A-Za-z0-9_]*)\}|@(keyword)\b|(?<![A-Za-z0-9._%+-])@([A-Za-z_][A-Za-z0-9_]*)',
);

String _templateVariableName(Match match) =>
    match.group(1) ?? match.group(2) ?? match.group(3) ?? match.group(4)!;

String substituteUrl(String template, Map<String, String> variables) {
  final single = templatePattern.firstMatch(template);
  if (single != null && single.start == 0 && single.end == template.length) {
    final name = _templateVariableName(single);
    final value = variables[name];
    if (value == null) {
      throw const StreamRuleFormatException('missing_template_variable');
    }
    return value;
  }
  return template.replaceAllMapped(templatePattern, (match) {
    final name = _templateVariableName(match);
    final value = variables[name];
    if (value == null) {
      throw const StreamRuleFormatException('missing_template_variable');
    }
    return Uri.encodeComponent(value);
  });
}

String substituteRaw(String template, Map<String, String> variables) {
  return template.replaceAllMapped(templatePattern, (match) {
    final name = _templateVariableName(match);
    final value = variables[name];
    if (value == null) {
      throw const StreamRuleFormatException('missing_template_variable');
    }
    return value;
  });
}

String substituteFormString(String template, Map<String, String> variables) {
  return template.replaceAllMapped(templatePattern, (match) {
    final name = _templateVariableName(match);
    final value = variables[name];
    if (value == null) {
      throw const StreamRuleFormatException('missing_template_variable');
    }
    return Uri.encodeQueryComponent(value);
  });
}

String encodeFormBody(Object? body) {
  if (body is! Map) {
    throw const StreamRuleFormatException('unsupported_body_template');
  }
  final pairs = <String>[];
  for (final entry in body.entries) {
    final key = entry.key;
    if (key is! String || key.isEmpty) {
      throw const StreamRuleFormatException('unsupported_body_template');
    }
    final value = entry.value;
    if (value is List) {
      for (final item in value) {
        pairs.add(
          '${Uri.encodeQueryComponent(key)}='
          '${Uri.encodeQueryComponent('$item')}',
        );
      }
    } else if (value is Map) {
      throw const StreamRuleFormatException('unsupported_body_template');
    } else {
      pairs.add(
        '${Uri.encodeQueryComponent(key)}='
        '${Uri.encodeQueryComponent('$value')}',
      );
    }
  }
  return pairs.join('&');
}

String _substituteBodyString(String template, Map<String, String> variables) {
  return template.replaceAllMapped(templatePattern, (match) {
    final name = _templateVariableName(match);
    final value = variables[name];
    if (value == null) {
      throw const StreamRuleFormatException('missing_template_variable');
    }
    final encoded = jsonEncode(value);
    return encoded.substring(1, encoded.length - 1);
  });
}

Object? substituteBody(
  Object? template,
  Map<String, String> variables, {
  bool stringAsJsonText = false,
}) {
  if (template is String) {
    return stringAsJsonText
        ? _substituteBodyString(template, variables)
        : substituteRaw(template, variables);
  }
  if (template is List) {
    return <Object?>[
      for (final item in template) substituteBody(item, variables),
    ];
  }
  if (template is Map) {
    final result = <String, Object?>{};
    for (final entry in template.entries) {
      final key = entry.key;
      if (key is! String) {
        throw const StreamRuleFormatException('unsupported_body_template');
      }
      if (templatePattern.hasMatch(key)) {
        throw const StreamRuleFormatException('unsupported_body_template');
      }
      result[key] = substituteBody(entry.value, variables);
    }
    return result;
  }
  return template;
}
