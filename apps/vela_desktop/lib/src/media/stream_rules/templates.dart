import 'dart:collection';
import 'dart:convert';
import 'dart:math';

import 'diagnostics.dart';
import 'models.dart';
import 'safety.dart';

// The page capture boundary only receives headers. Keep the method local
// without adding a wire header or changing the transport interface.
final class StageHeaders extends UnmodifiableMapView<String, String> {
  StageHeaders._(super.map, this.method, this._multipartBody);
  final String method;
  // Only the encoder below can bind its generated Content-Type to the
  // complete immutable body. Copying header values does not copy this proof.
  final String? _multipartBody;

  bool get generatedMultipart => _multipartBody != null;

  bool matchesMultipart(StreamRuleTransportRequest request) =>
      method == 'POST' && request.method == method && _multipartBody == request.body;
}

bool validMultipartFields(Object? fields) {
  if (fields is! Map || fields.length > 64) return false;
  final name = RegExp(r'^[A-Za-z0-9_.-]{1,64}$');
  final path = RegExp(r'[\r\n\x00\x5c/]|^[a-z]:|filename\s*=', caseSensitive: false);
  return fields.entries.every((entry) {
    final key = entry.key;
    final value = entry.value;
    return key is String && name.hasMatch(key) &&
        !const {'filename', 'boundary'}.contains(key.toLowerCase()) &&
        (value is num || value is bool || value is String && !path.hasMatch(value));
  });
}

String _encodeMultipart(Object? fields, Map<String, String> headers) {
  if (fields is! Map || !validMultipartFields(fields) ||
      StreamRuleSafety.unsafeRequestData(fields)) {
    throw const StreamRuleFormatException('unsafe_body');
  }
  final random = Random.secure();
  for (var attempt = 0; attempt < 4; attempt++) {
    final boundary = base64Url.encode(List.generate(24, (_) => random.nextInt(256)));
    if (fields.entries.any((e) => '${e.key}'.contains(boundary) ||
        '${e.value}'.contains(boundary))) {
      continue;
    }
    final buffer = StringBuffer();
    for (final entry in fields.entries) {
      buffer.write('--$boundary\r\nContent-Disposition: form-data; '
          'name="${entry.key}"\r\n\r\n${entry.value}\r\n');
    }
    headers['Content-Type'] = 'multipart/form-data; boundary=$boundary';
    return '${buffer.toString()}--$boundary--\r\n';
  }
  throw const StreamRuleFormatException('unsafe_body');
}

const episodeVariableNames = {
  'source',
  'url',
  'detailUrl',
  'chapterUrl',
  'chapterPath',
  'episodeUrl',
  'episodeId',
  'episodeIndex',
  'episodeNumber',
  'roadIndex',
  'roadNumber',
  'id',
  'vid',
  'nid',
};

final RegExp templatePattern = RegExp(
  r'\{\{\s*([A-Za-z_][A-Za-z0-9_]*)\s*\}\}|\{([A-Za-z_][A-Za-z0-9_]*)\}|'
  r'(?<![A-Za-z0-9._%+])@'
  // Protect a hyphen-ended mailbox local part (up to 64 ASCII characters).
  // Exclude a preceding @name so chained templates still expand before .html.
  r'(?!(?<=(?<![A-Za-z0-9._%+@-])[A-Za-z0-9._%+-]{1,63}-@)'
  r'[A-Za-z0-9-]+\.[A-Za-z0-9])'
  r'([A-Za-z_][A-Za-z0-9_]*)',
);

String templateVariableName(Match match) =>
    match.group(1) ?? match.group(2) ?? match.group(3)!;

String _templateValue(Map<String, String> variables, String name) {
  final value = variables[name];
  if (value != null) return value;
  if (variables.containsKey('episodeUrl') &&
      !variables.containsKey('episodeIndex') &&
      const {'episodeIndex', 'episodeNumber', 'nid'}.contains(name)) {
    throw const StreamRuleFormatException('invalid_selection');
  }
  throw const StreamRuleFormatException('missing_template_variable');
}

String substituteUrl(String template, Map<String, String> variables) {
  final single = templatePattern.firstMatch(template);
  if (single != null && single.start == 0 && single.end == template.length) {
    return _templateValue(variables, templateVariableName(single));
  }
  return template.replaceAllMapped(templatePattern, (match) {
    final name = templateVariableName(match);
    final value = _templateValue(variables, name);
    if (match.start == 0 &&
        (name == 'baseUrl' || name == 'baseURL') &&
        template.substring(match.end).startsWith('/')) {
      return value.replaceFirst(RegExp(r'/$'), '');
    }
    return Uri.encodeComponent(value);
  });
}

String substituteRaw(String template, Map<String, String> variables) {
  return template.replaceAllMapped(templatePattern, (match) {
    return _templateValue(variables, templateVariableName(match));
  });
}

String substituteFormString(String template, Map<String, String> variables) {
  return template.replaceAllMapped(templatePattern, (match) {
    final value = _templateValue(variables, templateVariableName(match));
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
    final value = _templateValue(variables, templateVariableName(match));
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

mixin StreamRequestTemplates {
  StreamRuleTransportRequest buildSearchRequest(
    CompiledStreamRule rule, {
    required String keyword,
    int page = 1,
  }) => buildRequest(rule, StreamRuleStageKind.search, <String, String>{
    'keyword': keyword,
    'page': '$page',
  });

  StreamRuleTransportRequest buildChapterRequest(
    CompiledStreamRule rule, {
    String? source,
    Uri? detailUrl,
    String? keyword,
    int page = 1,
  }) {
    final variables = <String, String>{};
    if (source != null && source.trim().isNotEmpty) {
      variables['source'] = source.trim();
    }
    variables['keyword'] = keyword ?? '';
    variables['page'] = '$page';
    final baseUri = rule.baseUri;
    if (baseUri != null) {
      variables['baseUrl'] = baseUri.toString();
      variables['baseURL'] = baseUri.toString();
    }
    var resolvedDetail = detailUrl;
    if (resolvedDetail == null && baseUri != null) {
      final rawSource = source?.trim() ?? '';
      if (rawSource.isNotEmpty &&
          !RegExp(r'[\x00-\x20\x7f\\<>"]').hasMatch(rawSource)) {
        try {
          resolvedDetail = StreamRuleUrlGuard.resolveUrl(
            rawSource,
            baseUri: baseUri,
          );
        } on StreamRuleFormatException {
          resolvedDetail = null;
        }
      }
    }
    if (resolvedDetail != null) {
      variables['source'] ??= resolvedDetail.toString();
      variables['detailPath'] = resolvedDetail.path;
      variables['url'] = resolvedDetail.toString();
      variables['detailUrl'] = resolvedDetail.toString();
    }
    return buildRequest(rule, StreamRuleStageKind.chapter, variables);
  }

  Map<String, String> episodeVariables(
    String source,
    StreamRuleChapter chapter,
  ) {
    final raw = chapter.rawUrl ?? chapter.url?.toString() ?? '';
    final uri = chapter.url ?? Uri.tryParse(raw);
    final query = uri?.queryParameters ?? const <String, String>{};
    final id = chapter.id ?? query['id'] ?? query['vid'] ?? raw;
    // Rules don't declare whether ordinal parameters count filtered slots.
    // Only reject a shifted chapter if a template actually needs that ordinal.
    final aligned = chapter.sourceSlot == null || chapter.sourceSlot == chapter.episodeIndex;
    final nid = query['nid'] ?? chapter.extra['nid'];
    return {
      'source': source,
      'url': uri?.toString() ?? raw,
      'detailUrl': uri?.toString() ?? raw,
      'chapterUrl': uri?.toString() ?? raw,
      'chapterPath': uri?.path ?? '',
      'roadNumber': '${chapter.roadNumber}',
      'roadIndex': '${chapter.roadIndex}',
      'episodeUrl': raw,
      if (aligned) 'episodeIndex': '${chapter.episodeIndex}',
      if (aligned) 'episodeNumber': '${chapter.episodeIndex + 1}',
      'id': id,
      'episodeId': id,
      'vid': query['vid'] ?? chapter.extra['vid'] ?? id,
      if (aligned || nid != null && nid.trim().isNotEmpty)
        'nid': nid ?? '${chapter.episodeIndex + 1}',
    };
  }

  StreamRuleTransportRequest buildEpisodePageRequest(
    CompiledStreamRule rule, {
    required String source,
    required StreamRuleChapter chapter,
  }) => buildRequest(
    rule,
    StreamRuleStageKind.play,
    episodeVariables(source, chapter),
  );

  StreamRuleTransportRequest buildRequest(
    CompiledStreamRule rule,
    StreamRuleStageKind stageKind,
    Map<String, String> variables,
  ) {
    final stage = rule.stages[stageKind];
    if (stage == null) {
      throw const StreamRuleFormatException('stage_not_compiled');
    }
    return buildStageRequest(rule, stage, variables);
  }

  StreamRuleTransportRequest buildStageRequest(
    CompiledStreamRule rule,
    CompiledStreamRuleStage stage,
    Map<String, String> variables,
  ) {
    final normalizedVariables = {
      if (rule.baseUri != null) ...{
        'baseUrl': rule.baseUri.toString(),
        'baseURL': rule.baseUri.toString(),
      },
      ...variables,
    };
    final stageKind = stage.kind;
    final urlText = substituteUrl(stage.urlTemplate, normalizedVariables);
    var uri = StreamRuleUrlGuard.resolveUrl(urlText, baseUri: rule.baseUri);
    if (stage.queryTemplate.isNotEmpty) {
      final query = <String, dynamic>{...uri.queryParametersAll};
      for (final entry in stage.queryTemplate.entries) {
        final value = entry.value;
        final raw = value is String
            ? substituteRaw(value, normalizedVariables)
            : value.toString();
        query[entry.key] = raw;
      }
      uri = uri.replace(queryParameters: query);
    }

    final headers = stage.headers.map(
      (name, value) => MapEntry(name, substituteRaw(value, normalizedVariables)),
    );
    if (StreamRuleSafety.declarativeHeaderRejectionCode(
          headers,
          ruleBaseUri: rule.baseUri,
          expanded: true,
        ) != null) {
      throw const StreamRuleFormatException('invalid_header');
    }

    if (stage.method == 'POST' && stage.bodyTemplate != null) {
      // Reject repeated large substitutions before allocating the expanded body.
      var remaining = 64 * 1024;
      final template = stage.bodyTemplate;
      final raw = template is String ? template : jsonEncode(template);
      for (final match in templatePattern.allMatches(raw)) {
        remaining -= normalizedVariables[templateVariableName(match)]?.length ?? 0;
        if (remaining < 0) throw const StreamRuleFormatException('body_too_large');
      }
    }
    String? multipartBody;
    Object? body;
    if (stage.method == 'GET' || stage.bodyType == StreamRuleBodyType.none) {
      headers.removeWhere((key, _) => key.toLowerCase() == 'content-type');
    } else if (stage.bodyType == StreamRuleBodyType.text ||
        stage.bodyType == StreamRuleBodyType.multipart) {
      headers.removeWhere((key, _) => key.toLowerCase() == 'content-type');
      if (stage.bodyType == StreamRuleBodyType.text) {
        headers['Content-Type'] = 'text/plain; charset=utf-8';
        body = substituteRaw(stage.bodyTemplate as String, normalizedVariables);
      } else {
        multipartBody = _encodeMultipart(substituteBody(stage.bodyTemplate, normalizedVariables), headers);
        body = multipartBody;
      }
    } else if (stage.formBody &&
        stage.bodyTemplate == null &&
        stage.method == 'POST') {
      // Move the already substituted query into the form, preserving
      // duplicate fields, literal plus signs and their original ordering.
      body = uri.query
          .split('&')
          .where((pair) => pair.isNotEmpty)
          .map((pair) {
            final eq = pair.indexOf('=');
            String encode(String text) =>
                Uri.encodeQueryComponent(Uri.decodeQueryComponent(text));
            final key = encode(eq < 0 ? pair : pair.substring(0, eq));
            final value = encode(eq < 0 ? '' : pair.substring(eq + 1));
            return '$key=$value';
          })
          .join('&');
      uri = Uri.parse(uri.toString().split('?').first);
      headers.removeWhere((name, _) => name.toLowerCase() == 'content-type');
      headers['Content-Type'] =
          'application/x-www-form-urlencoded; charset=utf-8';
    } else if (stage.bodyTemplate != null) {
      if (stage.formBody) {
        final template = stage.bodyTemplate;
        if (template is String) {
          body = substituteFormString(template, normalizedVariables);
        } else if (template is Map) {
          final substituted = substituteBody(template, normalizedVariables);
          body = encodeFormBody(substituted);
        } else {
          throw const StreamRuleFormatException('unsupported_body_template');
        }
        if (!headers.keys.any((name) => name.toLowerCase() == 'content-type')) {
          headers['Content-Type'] =
              'application/x-www-form-urlencoded; charset=utf-8';
        }
      } else {
        body = substituteBody(
          stage.bodyTemplate,
          normalizedVariables,
          stringAsJsonText: stage.bodyTemplate is String,
        );
        if (!headers.keys.any((name) => name.toLowerCase() == 'content-type')) {
          headers['Content-Type'] = 'application/json; charset=utf-8';
        }
      }
    }

    if (!StreamRuleUrlGuard.isSafeUri(uri) ||
        rule.preferHttpApi && stageKind == StreamRuleStageKind.play &&
            (StreamRuleSafety.hasCredentials(uri) || uri.hasFragment)) {
      throw const StreamRuleFormatException('unsafe_url');
    }
    if (body != null) {
      final encoded = body is String ? body : jsonEncode(body);
      if (utf8.encode(encoded).length > 64 * 1024) {
        throw const StreamRuleFormatException('body_too_large');
      }
      final fields = body is String && stage.formBody
          ? Uri(query: body).queryParametersAll : body;
      if (StreamRuleSafety.unsafeRequestData(fields)) {
        throw const StreamRuleFormatException('unsafe_body');
      }
    }
    return StreamRuleTransportRequest(
      stage: stageKind,
      format: stage.requestFormat,
      method: stage.method,
      uri: uri,
      headers: StageHeaders._(headers, stage.method, multipartBody),
      body: body,
    );
  }
}
