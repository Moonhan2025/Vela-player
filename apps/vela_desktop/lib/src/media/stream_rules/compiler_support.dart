import 'dart:convert';

import 'package:collection/collection.dart';

import 'diagnostics.dart';
import 'models.dart';
import 'safety.dart';
import 'selectors.dart';
import 'templates.dart';
import 'xpath_parser.dart';

const playSelectorKeys = [
  'urlPath', 'playUrlPath', 'mediaUrlPath', 'videoUrlPath',
  'jsonPath', 'resultPath', 'path',
];

abstract class RuleCompilation {
  RuleCompilation(this.document);

  final StreamRuleDocument document;
  final List<StreamRuleDiagnostic> diagnostics = <StreamRuleDiagnostic>[];

  Map<String, Object?> get payload => document.payload;

  static const _episodeFields = {
    'url', 'method', 'headers', 'query', 'body', 'data',
    'bodyType', 'contentType', 'charset', 'requestCharset',
  };

  // Normalize every declaration before handing the single request back to
  // the regular stage compiler. No field gets precedence by map order.
  Map<String, Object?>? combineEpisodeRequest(Object? page, Object? play) {
    if (page is! Map || play is! Map) return null;
    const empty = <String, Object?>{};
    final request = play.containsKey('request') ? play['request'] : empty;
    final response = play.containsKey('response') ? play['response'] : empty;
    const apiFields = {..._episodeFields, ...playSelectorKeys};
    const stepFields = {...apiFields, 'request', 'response'};
    if (request is! Map || response is! Map ||
        !page.keys.every(_episodeFields.contains) ||
        !play.keys.every(stepFields.contains) ||
        !request.keys.every(apiFields.contains) ||
        !response.keys.every(playSelectorKeys.contains)) {
      return null;
    }
    const equal = DeepCollectionEquality();
    final query = <String, Object?>{};
    final headers = <String, String>{};
    final urls = <String>{};
    final methods = <String>{};
    final types = <StreamRuleBodyType>{};
    String? typeName;
    Object? selector;
    Object? body;
    for (final source in [page, play, request, response]) {
      final fields = castMap(source);
      for (final key in playSelectorKeys.where(fields.containsKey)) {
        final path = fields[key];
        if (path == null || selector != null && !equal.equals(selector, path)) {
          return null;
        }
        selector = path;
      }
      final url = fields['url'];
      if (url != null && url != '') {
        if (url is! String || url.trim() != url) return null;
        urls.add(url);
      }
      if (fields.containsKey('method')) {
        final method = fields['method'];
        if (method is! String || method.trim().isEmpty) return null;
        methods.add(method.trim().toUpperCase());
      }
      if (fields.containsKey('query')) {
        final params = fields['query'];
        if (params is! Map) return null;
        for (final entry in params.entries) {
          final key = entry.key;
          if (key is! String || query.containsKey(key) && query[key] != entry.value) {
            return null;
          }
          query[key] = entry.value;
        }
      }
      if (fields.containsKey('headers') &&
          (fields['headers'] is! Map ||
              !mergeHeaders(headers, fields['headers'], rejectConflicts: true))) {
        return null;
      }
      if (!validateCharset(fields)) return null;
      for (final key in const ['bodyType', 'contentType']) {
        if (!fields.containsKey(key)) continue;
        final raw = fields[key];
        if (raw is! String || raw.trim().isEmpty) return null;
        final type = parseFormBodyType(raw);
        if (type == null) return null;
        types.add(type);
        typeName = raw;
      }
      for (final key in const ['body', 'data']) {
        final value = fields[key];
        if (_emptyBody(value)) {
          body ??= value;
        } else {
          if (!_emptyBody(body) && !equal.equals(body, value)) return null;
          body = value;
        }
      }
    }
    if (urls.length > 1 || methods.length > 1 || types.length > 1) return null;
    if (urls.isEmpty) {
      reportError('missing_request_url', '播放接口地址缺失');
      return null;
    }
    // buildStageRequest overlays the query map onto the URL. Only allow
    // that replacement if it preserves an identical, single value.
    if (query.isNotEmpty && urls.single.contains('?')) {
      try {
        final inline = Uri.parse(urls.single).queryParametersAll;
        for (final entry in query.entries) {
          final values = inline[entry.key];
          if (values != null &&
              (values.length != 1 || values.single != entry.value.toString())) {
            return null;
          }
        }
      } on FormatException {
        return null;
      }
    }
    return {
      'request': {
        'url': urls.single,
        if (methods.isNotEmpty) 'method': methods.single,
        'query': query,
        'headers': headers,
        'body': ?body,
        'bodyType': ?typeName,
      },
      'urlPath': selector,
    };
  }

  bool _emptyBody(Object? value) =>
      value == null || value == '' ||
      value is Map && value.isEmpty || value is List && value.isEmpty;

  bool validateChapterLayout(Map<String, Object?> config, String format) {
    const nested = {
      'roadsPath', 'roadNamePath', 'episodesPath', 'episodeNamePath',
      'episodeUrlPath', 'episodeIdPath', 'episodeUrlTemplate',
    };
    const delimited = {
      'roadNamesPath', 'roadEpisodesPath', 'roadSeparator',
      'episodeSeparator', 'fieldSeparator',
    };
    if (format == 'nested' && config.keys.any(delimited.contains) ||
        format == 'delimited' && config.keys.any(nested.contains)) {
      reportError('invalid_field', '章节响应不能同时声明两种结构');
      return false;
    }
    return true;
  }

  bool validateChapterEndpoint(String url, Uri? baseUri) {
    final probe = url.replaceAll(templatePattern, 'value');
    final parsed = Uri.tryParse(probe);
    if (parsed == null || parsed.hasFragment || url.startsWith('//') ||
        probe.contains('{') || probe.contains('}') ||
        templatePattern.firstMatch(url)?.group(0) == url ||
        StreamRuleChapterConfig.hasUnsafeEscape(url) ||
        parsed.hasScheme && !url.toLowerCase().startsWith('https://') ||
        !parsed.hasScheme && (baseUri == null || parsed.hasAuthority)) {
      reportError('unsafe_url', '章节请求需要固定公开主机或同源相对路径');
      return false;
    }
    if (!validateUrlTemplate(url, baseUri) ||
        probe != url && !validateUrlTemplate(probe, baseUri)) {
      return false;
    }
    if (StreamRuleSafety.hasCredentials(baseUri?.resolveUri(parsed) ?? parsed)) {
      reportError('unsafe_url', '章节请求不能包含凭据');
      return false;
    }
    return true;
  }

  // Scan execution declarations, not arbitrary text such as a rule title.
  bool hasProtobufConfig(Object? value) {
    if (value is List) return value.any(hasProtobufConfig);
    if (value is! Map) return false;
    const protocols = {'protobuf', 'protobufhttp'};
    for (final entry in value.entries) {
      final key = entry.key.toString().toLowerCase();
      final field = entry.value;
      if (protocols.contains(key) || key == 'protobufconfig' ||
          key == 'protobufhttpconfig' ||
          field is String &&
              (key.endsWith('mode') || key.endsWith('format') ||
               key.endsWith('type') || key == 'protocol' || key == 'encoding') &&
              protocols.contains(field.trim().toLowerCase()) ||
          hasProtobufConfig(field)) {
        return true;
      }
    }
    return false;
  }

  bool mergeHeaders(Map<String, String> headers, Object? rawHeaders, {
    bool rejectConflicts = false,
  }) {
    if (rawHeaders != null) {
      if (rawHeaders is! Map || rawHeaders.keys.any((key) => key is! String)) {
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
        if (rejectConflicts && headers.entries.any(
          (entry) => entry.key.toLowerCase() == lower && entry.value != value,
        )) {
          return false;
        }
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
        RegExp(r'[\x00-\x20\x7f\\<>"]')
            .hasMatch(template.replaceAll(templatePattern, 'x'))) {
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
    if (hasPlaceholder) {
      final authority = RegExp(
        r'^(?:https?:)?//([^/?#]+)',
        caseSensitive: false,
      ).firstMatch(template)?.group(1);
      if (authority != null &&
          (templatePattern.hasMatch(authority) ||
              !validateUrlTemplate(
                template.replaceAll(templatePattern, 'x'),
                baseUri,
              ))) {
        reportError('unsafe_url', '请求主机必须是明确的公开地址');
        return false;
      }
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

  bool validateCharset(Map<String, Object?> request) {
    for (final key in ['bodyType', 'contentType']) {
      if (request[key] != null && request[key] is! String) {
        reportError('unsupported_body_type', '请求体类型必须是字符串');
        return false;
      }
    }
    for (final key in ['charset', 'requestCharset']) {
      if (request.containsKey(key) &&
          !const {
            'utf8',
            'utf-8',
          }.contains(request[key]?.toString().trim().toLowerCase())) {
        reportError('unsupported_charset', '请求体仅支持 UTF-8 编码');
        return false;
      }
    }
    return true;
  }

  StreamRuleBodyType? parseFormBodyType(String? raw) {
    if (raw == null || raw.trim().isEmpty) return StreamRuleBodyType.json;
    final parts = raw.toLowerCase().split(';');
    for (final parameter in parts.skip(1)) {
      if (!RegExp(r'^charset\s*=\s*(?:utf-?8|"utf-?8")$')
          .hasMatch(parameter.trim())) {
        reportError('unsupported_charset', '请求体仅支持 UTF-8 编码');
        return null;
      }
    }
    switch (parts.first.trim()) {
      case 'application/json':
      case 'json':
        return StreamRuleBodyType.json;
      case 'none':
        return StreamRuleBodyType.none;
      case 'text':
      case 'raw':
      case 'text/plain':
        return StreamRuleBodyType.text;
      case 'multipart/form-data':
        return StreamRuleBodyType.multipart;
      case 'form':
      case 'urlencoded':
      case 'form-urlencoded':
      case 'application/x-www-form-urlencoded':
        return StreamRuleBodyType.formUrlEncoded;
      default:
        reportError('unsupported_body_type', '不支持的请求体类型');
        return null;
    }
  }

  StreamRuleBodyType? compileBody(
    StreamRuleStageKind stage,
    String method,
    String? raw,
    Object? body,
    Map<String, String> headers,
  ) {
    final before = diagnostics.length;
    final result = _compileBody(method, raw, body, headers);
    for (var i = before; i < diagnostics.length; i++) {
      final error = diagnostics[i];
      diagnostics[i] = StreamRuleDiagnostic(code: error.code, message: error.message,
          stage: stage, field: '${stage.key}.request.bodyType');
    }
    return result;
  }

  StreamRuleBodyType? _compileBody(
    String method,
    String? raw,
    Object? body,
    Map<String, String> headers,
  ) {
    final empty = _emptyBody(body);
    if (method == 'GET' && !empty) {
      reportError('body_requires_post', '请求体仅支持 POST');
      return null;
    }
    final content = headers.entries
        .where((e) => e.key.toLowerCase() == 'content-type').firstOrNull?.value;
    final type = parseFormBodyType(raw ?? content);
    if (type == null) return null;
    if (method == 'GET') return StreamRuleBodyType.none;
    if (content != null && parseFormBodyType(content) != type) {
      reportError('unsupported_body_type', '请求体类型与请求头不一致');
      return null;
    }
    if (type == StreamRuleBodyType.none && !empty ||
        type == StreamRuleBodyType.text && body is! String ||
        type == StreamRuleBodyType.multipart && !validMultipartFields(body) ||
        type == StreamRuleBodyType.formUrlEncoded &&
            body != null && body is! String && body is! Map) {
      reportError('unsupported_body_template', '请求体与声明的类型不匹配');
      return null;
    }
    if (body != null && !validateBodyTemplate(body)) return null;
    Object? fields = body;
    if (body is String) {
      try {
        if (type == StreamRuleBodyType.formUrlEncoded) {
          fields = Uri(query: body).queryParametersAll;
        } else if (type == StreamRuleBodyType.json) {
          fields = jsonDecode(body);
        }
      } on FormatException {
        // JSON text can contain placeholders that are only valid after substitution.
        if (type != StreamRuleBodyType.json) {
          reportError('invalid_field', '表单编码无效');
          return null;
        }
      }
    }
    if (fields is Map || fields is List) {
      final refusal = StreamRuleSafety.rejectionCode(fields, credentials: true);
      if (refusal != null) {
        reportError(refusal, '请求体包含受限内容');
        return null;
      }
      if (_jsonDepth(fields) > 16) {
        reportError('body_too_deep', '请求体模板嵌套过深');
        return null;
      }
    }
    if (StreamRuleSafety.unsafeRequestData(fields)) {
      reportError(StreamRuleSafety.containsScriptField(fields)
          ? 'dangerous_field' : 'secret_field', '请求体包含受限内容');
      return null;
    }
    return type;
  }

  void validateStageTemplates(
    Map<StreamRuleStageKind, CompiledStreamRuleStage> stages,
    Uri? base,
  ) {
    for (final initial in stages.values) {
      final available = <String>{
        if (base != null) ...['baseUrl', 'baseURL'],
        if (initial.kind == StreamRuleStageKind.play)
          ...episodeVariableNames
        else ...[
          'keyword',
          'page',
        ],
        if (initial.kind == StreamRuleStageKind.chapter) ...[
          'source',
          'url',
          'detailUrl',
          'detailPath',
        ],
      };
      for (var step = initial; ;) {
        bool invalid(String text, Set<String> names) =>
            RegExp(r'%s\b|\{\{')
                .hasMatch(text.replaceAll(templatePattern, '')) ||
            templatePattern
                .allMatches(text)
                .any((m) => !names.contains(templateVariableName(m)));
        final item = step.itemUrlTemplate;
        if ((item != null && invalid(item, {'source'})) ||
            [
              step.urlTemplate,
              ...step.headers.values,
              ...step.queryTemplate.values.whereType<String>(),
              if (step.bodyTemplate != null) jsonEncode(step.bodyTemplate),
            ].any((text) => invalid(text, available))) {
          reportError('missing_template_variable', '当前阶段无法展开请求变量');
          return;
        }
        if (step.method == 'POST') {
          for (final e in step.headers.entries) {
            if (e.key.toLowerCase() == 'content-type' &&
                parseFormBodyType(e.value) == null) {
              return;
            }
          }
          if (step.formBody &&
              step.bodyTemplate != null &&
              step.bodyTemplate is! Map &&
              step.bodyTemplate is! String) {
            reportError('unsupported_body_template', '表单内容必须为对象或字符串');
          }
        }
        final next = step.nextPlayStage;
        if (next == null) break;
        available.addAll(step.fieldNames);
        step = next;
      }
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
    Object raw,
    StreamRuleResponseFormat format, {
    required StreamRuleStageKind stage,
    required String field,
  }) {
    try {
      return parseFieldPlan(raw, format, stage: stage, field: '${stage.key}.$field');
    } on SelectorSyntaxException catch (error) {
      diagnostics.add(StreamRuleDiagnostic(
        code: error.code,
        message: '不支持的选择器表达式',
        stage: stage,
        field: '${stage.key}.$field',
      ));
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

Object? firstSelector(List<Map<String, Object?>?> maps, List<String> keys) {
  for (final map in maps) {
    if (map == null) continue;
    for (final key in keys) {
      final value = map[key];
      if (value == null || value is String && value.trim().isEmpty) continue;
      return value;
    }
  }
  return null;
}
