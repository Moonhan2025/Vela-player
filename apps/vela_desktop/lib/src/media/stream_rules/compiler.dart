import 'compiler_support.dart';
import 'diagnostics.dart';
import 'k1_compiler.dart';
import 'models.dart';
import 'safety.dart';
import 'selectors.dart';

const StreamRuleCompiler streamRuleCompiler = StreamRuleCompiler();

final class StreamRuleCompiler {
  const StreamRuleCompiler();

  StreamRuleCompileResult compile(StreamRuleDocument document) {
    final state = _CompileState(document);
    final result = state.compile();
    return result;
  }
}

final class _CompileState extends RuleCompilation with K1Compilation {
  _CompileState(super.document);

  @override
  late final Map<String, Object?> payload = _normalize(document.payload);

  Map<String, Object?> _normalize(Map<String, Object?> raw) {
    const fields = [
      'baseUrl',
      'searchURL',
      'searchList',
      'searchName',
      'searchResult',
      'searchMode',
      'searchApiConfig',
      'playMode',
      'playApiConfig',
      'apiLevel',
      'useLegacyParser',
      'useWebview',
      'chapterRoadName',
      'adBlocker',
      'chapterMode',
      'chapterURL',
      'chapterRoads',
      'chapterResult',
      'chapterApiConfig',
      'usePost',
      'deprecated',
      'multiSources',
      'userAgent',
      'referer',
    ];
    final names = {
      for (final field in fields) field.toLowerCase(): field,
      'searchlink': 'searchResult',
      'mulisources': 'multiSources',
      'chapterlist': 'chapterRoads',
      'chapterroadsname': 'chapterRoadName',
    };
    final result = {...raw};
    for (final entry in raw.entries) {
      final key = entry.key.toLowerCase().replaceAll('_', '');
      final name = names[key];
      if (name == null) continue;
      if (result.containsKey(name) && result[name] != entry.value) {
        reportError('invalid_field', '同一设置填写了不同的值，请删除重复项。');
      } else {
        result[name] = entry.value;
      }
    }
    for (final key in ['searchMode', 'chapterMode', 'playMode']) {
      if (result[key] != null && result[key] is! String) {
        reportError('invalid_field', '规则阶段的解析方式必须为字符串。');
      }
    }
    return result;
  }

  StreamRuleCompileResult compile() {
    bool? flag(String name) {
      final value = payload[name];
      if (value == null) return null;
      final parsed = StreamRuleSafety.parseSwitch(value);
      if (parsed == null) reportError('invalid_field', '规则开关值无效');
      return parsed;
    }

    final refusal = StreamRuleSafety.snapshotRejectionCode(document.payload);
    if (refusal != null) {
      reportError(refusal, switch (refusal) {
        'dangerous_field' || 'dangerous_value' => '规则包含自定义脚本或可执行内容',
        'auth_required' => '需规则登录（暂不支持）',
        _ => '规则包含受限内容',
      });
      return StreamRuleCompileResult(compiled: null, diagnostics: List.unmodifiable(diagnostics));
    }
    if (hasProtobufConfig(document.payload)) {
      reportError('unsupported_protocol', '不支持二进制协议配置');
      return StreamRuleCompileResult(compiled: null, diagnostics: List.unmodifiable(diagnostics));
    }
    if (!StreamRuleSafety.validApiLevels(payload)) {
      reportError('invalid_api_level', '规则 API 级别须为 1 到 99 的整数');
    }
    final legacy = flag('useLegacyParser');
    final blocker = payload['adBlocker'] is List ? true : flag('adBlocker');
    final webview = flag('useWebview') == true;
    for (final key in ['useNativePlayer', 'antiCrawlerEnabled']) {
      flag(key);
    }
    if (payload['playMode'] case final String mode) {
      if (!const {
        '',
        'api',
        'xpath',
        'webview',
      }.contains(mode.trim().toLowerCase())) {
        reportError('unsupported_play_mode', '不支持的播放方式');
      }
    }
    final multi = flag('multiSources');
    if (_isFlatK1()) validateCharset(payload);
    if (flag('deprecated') == true) reportError('deprecated', '作者已停用此规则');
    final baseUri = _parseBaseUri();
    final commonHeaders = _commonHeaders(baseUri);
    final stages = <StreamRuleStageKind, CompiledStreamRuleStage>{};
    if (commonHeaders != null) {
      if (_isFlatK1()) {
        final search = compileK1Search(baseUri, commonHeaders);
        if (search != null) stages[StreamRuleStageKind.search] = search;
        final chapter = compileK1Chapter(baseUri, commonHeaders);
        if (chapter != null) stages[StreamRuleStageKind.chapter] = chapter;
        final play = compileK1EpisodePage(baseUri, commonHeaders);
        if (play != null) stages[StreamRuleStageKind.play] = play;
      } else {
        final detailRaw = _stageMap('detail');
        for (final kind in StreamRuleStageKind.values) {
          Map<String, Object?>? raw;
          if (kind == StreamRuleStageKind.chapter) {
            raw =
                _stageMap('chapter') ??
                _stageMap('chapters') ??
                (detailRaw?['chapter'] is Map
                    ? castMap(detailRaw!['chapter'])
                    : null) ??
                (detailRaw?['chapters'] is Map
                    ? castMap(detailRaw!['chapters'])
                    : null);
          } else if (kind == StreamRuleStageKind.play) {
            raw =
                _stageMap('play') ??
                (detailRaw?['play'] is Map
                    ? castMap(detailRaw!['play'])
                    : null);
          } else {
            raw = _stageMap(kind.key);
          }
          if (raw == null) {
            if (kind == StreamRuleStageKind.search) {
              reportError('missing_stage', '缺少搜索阶段声明');
            }
            continue;
          }
          final stage = _compileStage(kind, raw, baseUri, commonHeaders);
          if (stage != null) stages[kind] = stage;
        }
      }
    }
    if (diagnostics.isEmpty) {
      if (_isFlatK1()) validateStageTemplates(stages, baseUri);
      if (!stages.containsKey(StreamRuleStageKind.chapter) &&
          (stages.containsKey(StreamRuleStageKind.play) || webview)) {
        reportError('missing_chapter', '缺少章节阶段');
      }
    }
    if (diagnostics.any((item) => item.isError)) {
      return StreamRuleCompileResult(
        compiled: null,
        diagnostics: List.unmodifiable(diagnostics),
      );
    }
    final compiled = CompiledStreamRule(
      document: document,
      multiSources: multi,
      useLegacyParser: legacy == true,
      webview: webview,
      adBlocker: blocker != false,
      validatedPlayApi: isPlayApi && _isFlatK1(),
      stages: Map.unmodifiable(stages),
      baseUri: baseUri,
      diagnostics: List.unmodifiable(diagnostics),
    );
    // Legacy search-only documents remain readable but never selectable.
    if (!compiled.canResolve &&
        (_isFlatK1() ||
            stages.containsKey(StreamRuleStageKind.play) ||
            webview)) {
      reportError('notPlayableDeclaratively', '缺少可用的播放入口');
      return StreamRuleCompileResult(
        compiled: null,
        diagnostics: List.unmodifiable(diagnostics),
      );
    }
    return StreamRuleCompileResult(
      compiled: compiled,
      diagnostics: List.unmodifiable(diagnostics),
    );
  }

  Uri? _parseBaseUri() {
    final raw = firstString(
      <Map<String, Object?>?>[payload, payload],
      const <String>['baseUrl', 'baseURL', 'base_url'],
    );
    if (raw == null) return null;
    try {
      return StreamRuleUrlGuard.parseBaseUrl(raw);
    } on StreamRuleFormatException {
      reportError('invalid_base_url', '站点地址无效，请使用 HTTP 或 HTTPS 地址');
      return null;
    }
  }

  bool _isFlatK1() {
    const keys = <String>{
      'searchURL',
      'searchList',
      'searchName',
      'searchResult',
      'searchMode',
      'searchApiConfig',
      'chapterMode',
      'chapterRoads',
      'chapterResult',
      'chapterApiConfig',
    };
    return keys.any(payload.containsKey);
  }

  Map<String, String>? _commonHeaders(Uri? baseUri) {
    final headers = <String, String>{};
    bool add(String name, String key) {
      final raw = payload[key];
      if (raw == null) return true;
      if (raw is! String) {
        reportError('invalid_field', '$key 字段类型无效');
        return false;
      }
      final value = raw.trim();
      if (value.isEmpty) return true;
      final code = StreamRuleSafety.declarativeHeaderRejectionCode(
        {name: value}, ruleBaseUri: baseUri,
      );
      if (code != null) {
        reportError(code, '请求头不安全');
        return false;
      }
      headers[name] = value;
      return true;
    }

    if (!add('User-Agent', 'userAgent')) return null;
    if (!add('Referer', 'referer')) return null;
    return headers;
  }

  Map<String, Object?>? _stageMap(String key) {
    final value = payload[key];
    if (value == null) return null;
    if (value is! Map) {
      reportError('invalid_field', '阶段声明必须为对象');
      return null;
    }
    return castMap(value);
  }

  CompiledStreamRuleStage? _compileStage(
    StreamRuleStageKind kind,
    Map<String, Object?> stageRaw,
    Uri? baseUri,
    Map<String, String> commonHeaders,
  ) {
    final before = diagnostics.length;
    final requestMap = stageRaw['request'] is Map
        ? castMap(stageRaw['request'])
        : const <String, Object?>{};
    final responseMap = stageRaw['response'] is Map
        ? castMap(stageRaw['response'])
        : const <String, Object?>{};
    final fieldsMap = responseMap['fields'] is Map
        ? castMap(responseMap['fields'])
        : (stageRaw['fields'] is Map
              ? castMap(stageRaw['fields'])
              : const <String, Object?>{});

    final rawUrl = firstString(
      <Map<String, Object?>?>[requestMap, stageRaw],
      const <String>['url', 'requestUrl', 'endpoint', 'api', 'path'],
    );
    if (rawUrl == null || rawUrl.trim().isEmpty) {
      reportError('missing_request_url', '阶段缺少请求地址');
      return null;
    }
    final urlTemplate = rawUrl.trim();
    if (!validateUrlTemplate(urlTemplate, baseUri)) return null;

    final rawMethod = firstString(
      <Map<String, Object?>?>[requestMap, stageRaw],
      const <String>['method'],
    );
    final method = (rawMethod ?? 'GET').trim().toUpperCase();
    if (method != 'GET' && method != 'POST') {
      reportError('unsupported_request_method', '仅支持 GET 与 POST 请求');
      return null;
    }

    final rawBody = requestMap.containsKey('body')
        ? requestMap['body']
        : requestMap.containsKey('data')
        ? requestMap['data']
        : stageRaw.containsKey('body')
        ? stageRaw['body']
        : stageRaw.containsKey('data')
        ? stageRaw['data']
        : stageRaw['template'];

    final requestFormatRaw = firstString(
      <Map<String, Object?>?>[stageRaw, requestMap],
      const <String>['requestType', 'requestFormat'],
    );
    final rootRequestFormat = firstString(
      <Map<String, Object?>?>[payload],
      const <String>['requestType', 'requestFormat'],
    );
    final requestFormat = _parseRequestFormat(
      requestFormatRaw ??
          rootRequestFormat ??
          (method == 'POST' || rawBody != null ? 'api' : 'xpath'),
    );
    if (requestFormat == null) return null;

    final responseFormatRaw = firstString(
      <Map<String, Object?>?>[responseMap, stageRaw],
      const <String>['responseType', 'format', 'type'],
    );
    final rootResponseFormat = firstString(
      <Map<String, Object?>?>[payload],
      const <String>['responseType', 'format'],
    );
    final responseFormat = _parseResponseFormat(
      responseFormatRaw ?? rootResponseFormat,
    );
    if (responseFormat == null) return null;

    final rawBodyType = firstString(
      <Map<String, Object?>?>[requestMap, stageRaw],
      const <String>['bodyType', 'bodyFormat'],
    );
    if (!validateCharset(requestMap) || !validateCharset(stageRaw)) return null;
    final headers = <String, String>{...commonHeaders};
    final rawHeaders = requestMap['headers'] ?? stageRaw['headers'];
    if (!mergeHeaders(headers, rawHeaders)) return null;
    final bodyType = compileBody(kind, method, rawBodyType ??
        (requestFormat == StreamRuleRequestFormat.xpath && rawBody != null ? 'form' : null),
        rawBody, headers);
    if (bodyType == null) return null;
    final listSelector = firstSelector(
      <Map<String, Object?>?>[responseMap, stageRaw],
      const <String>['list', 'items', 'results', 'chapterList'],
    );
    if (listSelector == null &&
        (kind == StreamRuleStageKind.search ||
            kind == StreamRuleStageKind.chapter ||
            kind == StreamRuleStageKind.play)) {
      reportError('missing_selector', '阶段缺少列表选择器');
      return null;
    }

    StreamRuleFieldPlan? listPlan;
    if (listSelector != null) {
      listPlan = compileSelector(listSelector, responseFormat, stage: kind, field: 'listPath');
      if (listPlan == null) return null;
    }

    final knownAliases = <String>{
      'id',
      'uid',
      'name',
      'title',
      'line',
      'lineName',
      'url',
      'href',
      'link',
      'result',
      'playUrl',
      'cover',
      'image',
      'poster',
      'pic',
      'description',
      'desc',
      'summary',
      'route',
    };

    final requiredFields = switch (kind) {
      StreamRuleStageKind.search => const <String>['name', 'url'],
      StreamRuleStageKind.detail => const <String>[],
      StreamRuleStageKind.chapter => const <String>['name', 'url'],
      StreamRuleStageKind.play => const <String>['name', 'url'],
    };
    final fieldAliases = switch (kind) {
      StreamRuleStageKind.search => const <String, List<String>>{
        'name': <String>['name', 'title'],
        'url': <String>['url', 'href', 'link', 'result'],
        'cover': <String>['cover', 'image', 'poster', 'pic'],
        'description': <String>['description', 'desc', 'summary'],
        'id': <String>['id', 'uid'],
      },
      StreamRuleStageKind.detail => const <String, List<String>>{
        'name': <String>['name', 'title'],
        'url': <String>['url', 'href', 'link', 'route'],
        'cover': <String>['cover', 'image', 'poster', 'pic'],
        'description': <String>['description', 'desc', 'summary'],
      },
      StreamRuleStageKind.chapter => const <String, List<String>>{
        'name': <String>['name', 'title'],
        'url': <String>['url', 'result', 'href', 'link'],
        'id': <String>['id', 'uid'],
      },
      StreamRuleStageKind.play => const <String, List<String>>{
        'name': <String>['name', 'line', 'lineName', 'title'],
        'url': <String>['url', 'result', 'href', 'link', 'playUrl', 'src'],
        'id': <String>['id', 'uid'],
      },
    };

    final fieldSelectors = <String, String>{};
    final fieldPlans = <String, StreamRuleFieldPlan>{};
    for (final entry in fieldAliases.entries) {
      final rawSelector = entry.key == 'url'
          ? firstSelector(<Map<String, Object?>?>[
                  fieldsMap,
                  responseMap,
                ], entry.value) ??
                firstSelector(
                  <Map<String, Object?>?>[stageRaw],
                  const <String>[
                    'result',
                    'href',
                    'link',
                    'playUrl',
                    'src',
                    'route',
                  ],
                )
          : firstSelector(<Map<String, Object?>?>[
              fieldsMap,
              responseMap,
              stageRaw,
            ], entry.value);
      if (rawSelector == null) continue;
      final plan = compileSelector(rawSelector, responseFormat, stage: kind, field: entry.key);
      if (plan == null) return null;
      fieldSelectors[entry.key] = plan.source;
      fieldPlans[entry.key] = plan;
    }
    for (final required in requiredFields) {
      if (!fieldPlans.containsKey(required)) {
        reportError('missing_selector', '阶段缺少必需字段选择器');
        return null;
      }
    }
    if (kind == StreamRuleStageKind.detail && fieldPlans.isEmpty) {
      reportError('missing_selector', '详情阶段缺少字段选择器');
      return null;
    }

    final extraPlans = <String, StreamRuleFieldPlan>{};
    for (final entry in fieldsMap.entries) {
      if (knownAliases.contains(entry.key)) continue;
      final value = entry.value;
      if (value is! String || value.trim().isEmpty) continue;
      final plan = compileSelector(value, responseFormat, stage: kind, field: 'extract[${extraPlans.length}]');
      if (plan == null) return null;
      extraPlans[entry.key] = plan;
    }

    if (diagnostics.length != before) return null;
    return CompiledStreamRuleStage(
      kind: kind,
      requestFormat: requestFormat,
      responseFormat: responseFormat,
      urlTemplate: urlTemplate,
      method: method,
      headers: Map.unmodifiable(headers),
      bodyTemplate: bodyType == StreamRuleBodyType.none ? null : rawBody,
      bodyType: bodyType,
      fieldSelectors: Map.unmodifiable(fieldSelectors),
      listSelector: listPlan?.source,
      listPlan: listPlan,
      fieldPlans: Map.unmodifiable(fieldPlans),
      extraPlans: Map.unmodifiable(extraPlans),
    );
  }

  StreamRuleRequestFormat? _parseRequestFormat(String? raw) {
    if (raw == null || raw.trim().isEmpty) {
      return StreamRuleRequestFormat.xpath;
    }
    switch (raw.trim().toLowerCase()) {
      case 'xpath':
      case 'html':
      case 'xml':
      case 'default':
        return StreamRuleRequestFormat.xpath;
      case 'api':
      case 'json':
      case 'jsonpath':
        return StreamRuleRequestFormat.api;
      default:
        reportError('unsupported_request_format', '不支持的请求模式');
        return null;
    }
  }

  StreamRuleResponseFormat? _parseResponseFormat(String? raw) {
    if (raw == null || raw.trim().isEmpty) {
      return StreamRuleResponseFormat.xpath;
    }
    switch (raw.trim().toLowerCase()) {
      case 'xpath':
      case 'html':
      case 'xml':
      case 'default':
        return StreamRuleResponseFormat.xpath;
      case 'api':
      case 'json':
      case 'jsonpath':
        return StreamRuleResponseFormat.api;
      default:
        reportError('unsupported_response_format', '不支持的响应模式');
        return null;
    }
  }
}
