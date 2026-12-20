import 'compiler_support.dart';
import 'diagnostics.dart';
import 'models.dart';
import 'safety.dart';
import 'selectors.dart';
import 'templates.dart';

mixin K1Compilation on RuleCompilation {
  CompiledStreamRuleStage? compileK1Search(
    Uri? baseUri,
    Map<String, String> headers,
  ) {
    final before = diagnostics.length;
    final mode =
        (firstString(
                  <Map<String, Object?>?>[payload],
                  const <String>['searchMode'],
                ) ??
                'xpath')
            .toLowerCase();
    if (mode == 'xpath') {
      final url = firstString(
        <Map<String, Object?>?>[payload],
        const <String>['searchURL'],
      );
      if (url == null) {
        reportError('missing_request_url', '搜索地址缺失');
        return null;
      }
      if (!validateUrlTemplate(url, baseUri)) return null;
      final listRaw = firstString(
        <Map<String, Object?>?>[payload],
        const <String>['searchList'],
      );
      final nameRaw = firstString(
        <Map<String, Object?>?>[payload],
        const <String>['searchName'],
      );
      final resultRaw = firstString(
        <Map<String, Object?>?>[payload],
        const <String>['searchResult'],
      );
      if (listRaw == null || nameRaw == null || resultRaw == null) {
        reportError('missing_selector', '请补全搜索结果列表、名称和详情链接的查找方式');
        return null;
      }
      final listPlan = compileSelector(listRaw, StreamRuleResponseFormat.xpath);
      final namePlan = compileSelector(nameRaw, StreamRuleResponseFormat.xpath);
      final urlPlan = compileSelector(
        resultRaw,
        StreamRuleResponseFormat.xpath,
      );
      if (listPlan == null || namePlan == null || urlPlan == null) return null;
      if (diagnostics.length != before) return null;
      final rawUsePost = payload['usePost'];
      final usePost = switch (rawUsePost) {
        null || false || 0 => false,
        true || 1 => true,
        String s => switch (s.trim().toLowerCase()) {
          '' || 'false' || '0' => false,
          'true' || '1' => true,
          _ => null,
        },
        _ => null,
      };
      if (usePost == null) {
        reportError('invalid_field', '搜索提交方式只能设为开启或关闭');
        return null;
      }
      final method = usePost ? 'POST' : 'GET';
      return CompiledStreamRuleStage(
        kind: StreamRuleStageKind.search,
        requestFormat: StreamRuleRequestFormat.xpath,
        responseFormat: StreamRuleResponseFormat.xpath,
        urlTemplate: url,
        method: method,
        headers: Map.unmodifiable(headers),
        bodyTemplate: null,
        formBody: usePost,
        fieldSelectors: Map.unmodifiable(<String, String>{
          'name': nameRaw,
          'url': resultRaw,
        }),
        listSelector: listRaw,
        listPlan: listPlan,
        fieldPlans: Map.unmodifiable(<String, StreamRuleFieldPlan>{
          'name': namePlan,
          'url': urlPlan,
        }),
        extraPlans: const <String, StreamRuleFieldPlan>{},
      );
    }
    if (mode != 'api') {
      reportError('unsupported_search_mode', '不支持的搜索模式');
      return null;
    }
    final configRaw = payload['searchApiConfig'];
    if (configRaw is! Map) {
      reportError('missing_field', '搜索 API 配置缺失');
      return null;
    }
    final config = castMap(configRaw);
    final requestRaw = config['request'];
    if (requestRaw is! Map) {
      reportError('missing_field', '搜索 API 请求配置缺失');
      return null;
    }
    final request = castMap(requestRaw);
    headers = {...headers};
    if (!mergeHeaders(headers, config['headers']) ||
        !mergeHeaders(headers, request['headers'])) {
      return null;
    }
    final url = firstString(
      <Map<String, Object?>?>[request],
      const <String>['url'],
    );
    if (url == null) {
      reportError('missing_request_url', '搜索 API 地址缺失');
      return null;
    }
    if (!validateUrlTemplate(url, baseUri)) return null;
    final method =
        (firstString(
                  <Map<String, Object?>?>[request],
                  const <String>['method'],
                ) ??
                'GET')
            .toUpperCase();
    if (method != 'GET' && method != 'POST') {
      reportError('unsupported_request_method', '仅支持 GET 与 POST 请求');
      return null;
    }
    final query = request['query'] is Map
        ? castMap(request['query'])
        : const <String, Object?>{};
    if (request.containsKey('query') && request['query'] is! Map) {
      reportError('invalid_field', '查询参数必须为对象');
      return null;
    }
    if (!_validateQueryTemplate(query)) return null;
    final bodyTypeRaw = firstString(
      <Map<String, Object?>?>[request],
      const <String>['bodyType'],
    );
    final formBody = parseFormBodyType(bodyTypeRaw);
    if (formBody == null) return null;
    final body = request.containsKey('body')
        ? request['body']
        : request['data'];
    if (body != null && method != 'POST') {
      reportError('body_requires_post', '请求体仅支持 POST');
      return null;
    }
    if (body != null && !validateBodyTemplate(body)) return null;

    final listRaw = firstString(
      <Map<String, Object?>?>[config],
      const <String>['listPath'],
    );
    final nameRaw = firstString(
      <Map<String, Object?>?>[config],
      const <String>['namePath'],
    );
    final sourceRaw = firstString(
      <Map<String, Object?>?>[config],
      const <String>['sourcePath'],
    );
    if (listRaw == null || nameRaw == null || sourceRaw == null) {
      reportError('missing_selector', '搜索 API 字段路径缺失');
      return null;
    }
    String? itemUrlTemplate;
    final rawSourceTemplate = config['sourceTemplate'];
    if (rawSourceTemplate != null) {
      if (rawSourceTemplate is! String) {
        reportError('invalid_field', 'sourceTemplate 类型无效');
        return null;
      }
      final trimmed = rawSourceTemplate.trim();
      if (trimmed.isNotEmpty) {
        if (!validateUrlTemplate(trimmed, baseUri)) return null;
        itemUrlTemplate = trimmed;
      }
    }
    final listPlan = compileSelector(listRaw, StreamRuleResponseFormat.api);
    final namePlan = compileSelector(nameRaw, StreamRuleResponseFormat.api);
    final sourcePlan = compileSelector(sourceRaw, StreamRuleResponseFormat.api);
    if (listPlan == null || namePlan == null || sourcePlan == null) return null;
    if (diagnostics.length != before) return null;

    return CompiledStreamRuleStage(
      kind: StreamRuleStageKind.search,
      requestFormat: StreamRuleRequestFormat.api,
      responseFormat: StreamRuleResponseFormat.api,
      urlTemplate: url,
      method: method,
      headers: Map.unmodifiable(headers),
      bodyTemplate: body,
      fieldSelectors: Map.unmodifiable(<String, String>{
        'name': nameRaw,
        'source': sourceRaw,
      }),
      listSelector: listRaw,
      listPlan: listPlan,
      fieldPlans: Map.unmodifiable(<String, StreamRuleFieldPlan>{
        'name': namePlan,
        'source': sourcePlan,
      }),
      extraPlans: const <String, StreamRuleFieldPlan>{},
      queryTemplate: Map.unmodifiable(query),
      itemUrlTemplate: itemUrlTemplate,
      formBody: formBody,
    );
  }

  CompiledStreamRuleStage? compileK1Chapter(
    Uri? baseUri,
    Map<String, String> headers,
  ) {
    final before = diagnostics.length;
    final mode =
        (firstString(
                  <Map<String, Object?>?>[payload],
                  const <String>['chapterMode'],
                ) ??
                'xpath')
            .toLowerCase();
    if (mode == 'xpath') {
      final urlTemplate =
          firstString(
            <Map<String, Object?>?>[payload],
            const <String>['chapterURL', 'chapterUrl'],
          ) ??
          '@url';
      if (!validateUrlTemplate(urlTemplate, baseUri)) return null;
      final roadsRaw = firstString(
        <Map<String, Object?>?>[payload],
        const <String>['chapterRoads'],
      );
      final resultRaw = firstString(
        <Map<String, Object?>?>[payload],
        const <String>['chapterResult'],
      );
      if (roadsRaw == null || resultRaw == null) {
        reportError('missing_selector', '请补全播放线路和分集链接的查找方式');
        return null;
      }
      final roadsPlan = compileSelector(
        roadsRaw,
        StreamRuleResponseFormat.xpath,
      );
      final resultPlan = compileSelector(
        resultRaw,
        StreamRuleResponseFormat.xpath,
      );
      if (roadsPlan == null || resultPlan == null) return null;
      if (diagnostics.length != before) return null;
      return CompiledStreamRuleStage(
        kind: StreamRuleStageKind.chapter,
        requestFormat: StreamRuleRequestFormat.xpath,
        responseFormat: StreamRuleResponseFormat.xpath,
        urlTemplate: urlTemplate,
        method: 'GET',
        headers: Map.unmodifiable(headers),
        bodyTemplate: null,
        fieldSelectors: Map.unmodifiable(<String, String>{
          'road': roadsRaw,
          'chapter': resultRaw,
        }),
        listSelector: roadsRaw,
        listPlan: roadsPlan,
        fieldPlans: const <String, StreamRuleFieldPlan>{},
        extraPlans: const <String, StreamRuleFieldPlan>{},
        chapterConfig: StreamRuleChapterConfig(
          layout: StreamRuleChapterLayout.xpathRoads,
          episodeSelectorPlan: resultPlan,
        ),
      );
    }
    if (mode != 'api') {
      reportError('unsupported_chapter_mode', '不支持的章节模式');
      return null;
    }
    final configRaw = payload['chapterApiConfig'];
    if (configRaw is! Map) {
      reportError('missing_field', '章节 API 配置缺失');
      return null;
    }
    final config = castMap(configRaw);
    final requestRaw = config['request'];
    if (requestRaw is! Map) {
      reportError('missing_field', '章节 API 请求配置缺失');
      return null;
    }
    final request = castMap(requestRaw);
    headers = {...headers};
    if (!mergeHeaders(headers, config['headers']) ||
        !mergeHeaders(headers, request['headers'])) {
      return null;
    }
    final url = firstString(
      <Map<String, Object?>?>[request],
      const <String>['url'],
    );
    if (url == null) {
      reportError('missing_request_url', '章节 API 地址缺失');
      return null;
    }
    if (!validateUrlTemplate(url, baseUri)) return null;
    final method =
        (firstString(
                  <Map<String, Object?>?>[request],
                  const <String>['method'],
                ) ??
                'GET')
            .toUpperCase();
    if (method != 'GET' && method != 'POST') {
      reportError('unsupported_request_method', '仅支持 GET 与 POST 请求');
      return null;
    }
    final query = request['query'] is Map
        ? castMap(request['query'])
        : const <String, Object?>{};
    if (request.containsKey('query') && request['query'] is! Map) {
      reportError('invalid_field', '查询参数必须为对象');
      return null;
    }
    if (!_validateQueryTemplate(query)) return null;
    final bodyTypeRaw = firstString(
      <Map<String, Object?>?>[request],
      const <String>['bodyType'],
    );
    final formBody = parseFormBodyType(bodyTypeRaw);
    if (formBody == null) return null;
    final body = request.containsKey('body')
        ? request['body']
        : request['data'];
    if (body != null && method != 'POST') {
      reportError('body_requires_post', '请求体仅支持 POST');
      return null;
    }
    if (body != null && !validateBodyTemplate(body)) return null;

    final format =
        (firstString(
                  <Map<String, Object?>?>[config],
                  const <String>['format'],
                ) ??
                'nested')
            .toLowerCase();
    if (format == 'nested') {
      final roadsRaw = firstString(
        <Map<String, Object?>?>[config],
        const <String>['roadsPath'],
      );
      final roadNameRaw = firstString(
        <Map<String, Object?>?>[config],
        const <String>['roadNamePath'],
      );
      final episodesRaw = firstString(
        <Map<String, Object?>?>[config],
        const <String>['episodesPath'],
      );
      final episodeNameRaw = firstString(
        <Map<String, Object?>?>[config],
        const <String>['episodeNamePath'],
      );
      final episodeUrlRaw = firstString(
        <Map<String, Object?>?>[config],
        const <String>['episodeUrlPath'],
      );
      if (episodesRaw == null ||
          episodeNameRaw == null ||
          episodeUrlRaw == null) {
        reportError('missing_selector', '章节 API 字段路径缺失');
        return null;
      }
      final flatEpisodes = roadsRaw == null && roadNameRaw == null;
      if (!flatEpisodes && (roadsRaw == null || roadNameRaw == null)) {
        reportError('missing_selector', '章节 API 字段路径缺失');
        return null;
      }
      final roadsPlan = roadsRaw == null
          ? null
          : compileSelector(roadsRaw, StreamRuleResponseFormat.api);
      final roadNamePlan = roadNameRaw == null
          ? null
          : compileSelector(roadNameRaw, StreamRuleResponseFormat.api);
      final episodesPlan = compileSelector(
        episodesRaw,
        StreamRuleResponseFormat.api,
      );
      final episodeNamePlan = compileSelector(
        episodeNameRaw,
        StreamRuleResponseFormat.api,
      );
      final episodeUrlPlan = compileSelector(
        episodeUrlRaw,
        StreamRuleResponseFormat.api,
      );
      if ((!flatEpisodes && (roadsPlan == null || roadNamePlan == null)) ||
          episodesPlan == null ||
          episodeNamePlan == null ||
          episodeUrlPlan == null) {
        return null;
      }
      if (diagnostics.length != before) return null;
      return CompiledStreamRuleStage(
        kind: StreamRuleStageKind.chapter,
        requestFormat: StreamRuleRequestFormat.api,
        responseFormat: StreamRuleResponseFormat.api,
        urlTemplate: url,
        method: method,
        headers: Map.unmodifiable(headers),
        bodyTemplate: body,
        formBody: formBody,
        fieldSelectors: Map.unmodifiable(<String, String>{
          ...(roadNameRaw == null
              ? const <String, String>{}
              : <String, String>{'roadName': roadNameRaw}),
          'episodes': episodesRaw,
          'episodeName': episodeNameRaw,
          'episodeUrl': episodeUrlRaw,
        }),
        listSelector: roadsRaw,
        listPlan: roadsPlan,
        fieldPlans: const <String, StreamRuleFieldPlan>{},
        extraPlans: const <String, StreamRuleFieldPlan>{},
        queryTemplate: Map.unmodifiable(query),
        chapterConfig: StreamRuleChapterConfig(
          layout: StreamRuleChapterLayout.apiNested,
          roadNamePlan: roadNamePlan,
          episodesPlan: episodesPlan,
          episodeNamePlan: episodeNamePlan,
          episodeUrlPlan: episodeUrlPlan,
        ),
      );
    }
    if (format == 'delimited') {
      final roadNamesRaw = firstString(
        <Map<String, Object?>?>[config],
        const <String>['roadNamesPath'],
      );
      final roadEpisodesRaw = firstString(
        <Map<String, Object?>?>[config],
        const <String>['roadEpisodesPath'],
      );
      final roadSeparator = firstString(
        <Map<String, Object?>?>[config],
        const <String>['roadSeparator'],
      );
      final episodeSeparator = firstString(
        <Map<String, Object?>?>[config],
        const <String>['episodeSeparator'],
      );
      final fieldSeparator = firstString(
        <Map<String, Object?>?>[config],
        const <String>['fieldSeparator'],
      );
      if (roadNamesRaw == null ||
          roadEpisodesRaw == null ||
          roadSeparator == null ||
          episodeSeparator == null ||
          fieldSeparator == null) {
        reportError('missing_selector', '章节分隔配置缺失');
        return null;
      }
      if (roadSeparator.length > 16 ||
          episodeSeparator.length > 16 ||
          fieldSeparator.length > 16) {
        reportError('invalid_field', '章节分隔符过长');
        return null;
      }
      final roadNamesPlan = compileSelector(
        roadNamesRaw,
        StreamRuleResponseFormat.api,
      );
      final roadEpisodesPlan = compileSelector(
        roadEpisodesRaw,
        StreamRuleResponseFormat.api,
      );
      if (roadNamesPlan == null || roadEpisodesPlan == null) return null;
      if (diagnostics.length != before) return null;
      return CompiledStreamRuleStage(
        kind: StreamRuleStageKind.chapter,
        requestFormat: StreamRuleRequestFormat.api,
        responseFormat: StreamRuleResponseFormat.api,
        urlTemplate: url,
        method: method,
        headers: Map.unmodifiable(headers),
        bodyTemplate: body,
        formBody: formBody,
        fieldSelectors: Map.unmodifiable(<String, String>{
          'roadNames': roadNamesRaw,
          'roadEpisodes': roadEpisodesRaw,
        }),
        listSelector: null,
        listPlan: null,
        fieldPlans: const <String, StreamRuleFieldPlan>{},
        extraPlans: const <String, StreamRuleFieldPlan>{},
        queryTemplate: Map.unmodifiable(query),
        chapterConfig: StreamRuleChapterConfig(
          layout: StreamRuleChapterLayout.apiDelimited,
          roadNamesPlan: roadNamesPlan,
          roadEpisodesPlan: roadEpisodesPlan,
          roadSeparator: roadSeparator,
          episodeSeparator: episodeSeparator,
          fieldSeparator: fieldSeparator,
        ),
      );
    }
    reportError('unsupported_chapter_format', '不支持的章节响应格式');
    return null;
  }

  CompiledStreamRuleStage? compileK1EpisodePage(
    Uri? baseUri,
    Map<String, String> headers,
  ) {
    final configRaw = payload['chapterApiConfig'];
    if (configRaw is! Map) return null;
    final config = castMap(configRaw);
    final episodePageRaw = config['episodePage'];
    if (episodePageRaw == null) return null;
    if (episodePageRaw is! Map) {
      reportError('invalid_field', '播放页配置必须为对象');
      return null;
    }
    final episodePage = castMap(episodePageRaw);
    headers = {...headers};
    final chapterRequest = config['request'];
    if (!mergeHeaders(headers, config['headers']) ||
        (chapterRequest is Map &&
            !mergeHeaders(headers, chapterRequest['headers'])) ||
        !mergeHeaders(headers, episodePage['headers'])) {
      return null;
    }
    final url = firstString(
      <Map<String, Object?>?>[episodePage],
      const <String>['url'],
    );
    if (url == null) {
      reportError('missing_request_url', '播放页地址缺失');
      return null;
    }
    if (!validateUrlTemplate(url, baseUri)) return null;
    final method =
        (firstString(
                  <Map<String, Object?>?>[episodePage],
                  const <String>['method'],
                ) ??
                'GET')
            .toUpperCase();
    if (method != 'GET' && method != 'POST') {
      reportError('unsupported_request_method', '仅支持 GET 与 POST 请求');
      return null;
    }
    final query = episodePage['query'] is Map
        ? castMap(episodePage['query'])
        : const <String, Object?>{};
    if (episodePage.containsKey('query') && episodePage['query'] is! Map) {
      reportError('invalid_field', '查询参数必须为对象');
      return null;
    }
    if (!_validateQueryTemplate(query)) return null;
    final bodyTypeRaw = firstString(
      <Map<String, Object?>?>[episodePage],
      const <String>['bodyType'],
    );
    final formBody = parseFormBodyType(bodyTypeRaw);
    if (formBody == null) return null;
    final body = episodePage.containsKey('body')
        ? episodePage['body']
        : episodePage['data'];
    if (body != null && method != 'POST') {
      reportError('body_requires_post', '请求体仅支持 POST');
      return null;
    }
    if (body != null && !validateBodyTemplate(body)) return null;
    return CompiledStreamRuleStage(
      kind: StreamRuleStageKind.play,
      requestFormat: StreamRuleRequestFormat.api,
      responseFormat: StreamRuleResponseFormat.xpath,
      urlTemplate: url,
      method: method,
      headers: Map.unmodifiable(headers),
      bodyTemplate: body,
      formBody: formBody,
      fieldSelectors: const <String, String>{},
      listSelector: null,
      listPlan: null,
      fieldPlans: const <String, StreamRuleFieldPlan>{},
      extraPlans: const <String, StreamRuleFieldPlan>{},
      queryTemplate: Map.unmodifiable(query),
    );
  }

  bool _validateQueryTemplate(Map<String, Object?> query) {
    if (query.length > 32) {
      reportError('too_many_query_parameters', '查询参数数量超限');
      return false;
    }
    for (final entry in query.entries) {
      final key = entry.key;
      if (!RegExp(r'^[A-Za-z0-9_.-]{1,64}$').hasMatch(key) ||
          templatePattern.hasMatch(key)) {
        reportError('invalid_field', '查询参数名称无效');
        return false;
      }
      final value = entry.value;
      if (value is! String && value is! num && value is! bool) {
        reportError('invalid_field', '查询参数值类型无效');
        return false;
      }
      if (value is String &&
          (StreamRuleSafety.containsSecretValue(value) ||
              StreamRuleSafety.containsDangerousValue(value))) {
        reportError('dangerous_value', '查询参数包含受限内容');
        return false;
      }
    }
    return true;
  }
}
