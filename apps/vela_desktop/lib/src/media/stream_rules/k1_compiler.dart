import 'dart:convert';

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
      final listPlan = compileSelector(listRaw, StreamRuleResponseFormat.xpath,
          stage: StreamRuleStageKind.search, field: 'listPath');
      final namePlan = compileSelector(nameRaw, StreamRuleResponseFormat.xpath,
          stage: StreamRuleStageKind.search, field: 'namePath');
      final urlPlan = compileSelector(resultRaw, StreamRuleResponseFormat.xpath,
          stage: StreamRuleStageKind.search, field: 'urlPath');
      if (listPlan == null || namePlan == null || urlPlan == null) return null;
      if (diagnostics.length != before) return null;
      final usePost = StreamRuleSafety.parseSwitch(payload['usePost'] ?? false);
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
    if (!validateCharset(config) || !validateCharset(request)) return null;
    final bodyTypeRaw =
        firstString(
          <Map<String, Object?>?>[request],
          const <String>['bodyType', 'contentType'],
        ) ??
        headers.entries
            .where((e) => e.key.toLowerCase() == 'content-type')
            .firstOrNull
            ?.value;
    final body = request.containsKey('body') ? request['body'] : request['data'];
    final bodyType = compileBody(StreamRuleStageKind.search, method,
        bodyTypeRaw, body, headers);
    if (bodyType == null) return null;

    final listRaw = firstSelector(
      <Map<String, Object?>?>[config],
      const <String>['listPath'],
    );
    final nameRaw = firstSelector(
      <Map<String, Object?>?>[config],
      const <String>['namePath'],
    );
    final sourceRaw = firstSelector(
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
    final listPlan = compileSelector(listRaw, StreamRuleResponseFormat.api,
          stage: StreamRuleStageKind.search, field: 'listPath');
    final namePlan = compileSelector(nameRaw, StreamRuleResponseFormat.api,
          stage: StreamRuleStageKind.search, field: 'namePath');
    final sourcePlan = compileSelector(sourceRaw, StreamRuleResponseFormat.api,
          stage: StreamRuleStageKind.search, field: 'sourcePath');
    if (listPlan == null || namePlan == null || sourcePlan == null) return null;
    if (diagnostics.length != before) return null;

    return CompiledStreamRuleStage(
      kind: StreamRuleStageKind.search,
      requestFormat: StreamRuleRequestFormat.api,
      responseFormat: StreamRuleResponseFormat.api,
      urlTemplate: url,
      method: method,
      headers: Map.unmodifiable(headers),
      bodyTemplate: bodyType == StreamRuleBodyType.none ? null : body,
      fieldSelectors: Map.unmodifiable(<String, String>{
        'name': namePlan.source,
        'source': sourcePlan.source,
      }),
      listSelector: listPlan.source,
      listPlan: listPlan,
      fieldPlans: Map.unmodifiable(<String, StreamRuleFieldPlan>{
        'name': namePlan,
        'source': sourcePlan,
      }),
      extraPlans: const <String, StreamRuleFieldPlan>{},
      queryTemplate: Map.unmodifiable(query),
      itemUrlTemplate: itemUrlTemplate,
      bodyType: bodyType,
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
      final roadsPlan = compileSelector(roadsRaw, StreamRuleResponseFormat.xpath,
          stage: StreamRuleStageKind.chapter, field: 'roadsPath');
      final resultPlan = compileSelector(resultRaw, StreamRuleResponseFormat.xpath,
          stage: StreamRuleStageKind.chapter, field: 'episodesPath');
      final label = firstString(
        [payload],
        const ['chapterRoadName', 'chapterRoadsName', 'roadName'],
      );
      final labelPlan = label == null
          ? null
          : compileSelector(label, StreamRuleResponseFormat.xpath,
          stage: StreamRuleStageKind.chapter, field: 'roadNamePath');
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
          'road': roadsPlan.source,
          'chapter': resultRaw,
        }),
        listSelector: roadsPlan.source,
        listPlan: roadsPlan,
        fieldPlans: const <String, StreamRuleFieldPlan>{},
        extraPlans: const <String, StreamRuleFieldPlan>{},
        chapterConfig: StreamRuleChapterConfig(
          layout: StreamRuleChapterLayout.xpathRoads,
          episodeSelectorPlan: resultPlan,
          roadNamePlan: labelPlan,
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
    if (!validateCharset(config) || !validateCharset(request)) return null;
    final bodyTypeRaw =
        firstString(
          <Map<String, Object?>?>[request],
          const <String>['bodyType', 'contentType'],
        ) ??
        headers.entries
            .where((e) => e.key.toLowerCase() == 'content-type')
            .firstOrNull
            ?.value;
    final body = request.containsKey('body') ? request['body'] : request['data'];
    final bodyType = compileBody(StreamRuleStageKind.chapter, method,
        bodyTypeRaw, body, headers);
    if (bodyType == null) return null;

    final format =
        (firstString(
                  <Map<String, Object?>?>[config],
                  const <String>['format'],
                ) ??
                'nested')
            .toLowerCase();
    if (format == 'nested') {
      final roadsRaw = firstSelector(
        <Map<String, Object?>?>[config],
        const <String>['roadsPath'],
      );
      final roadNameRaw = firstSelector(
        <Map<String, Object?>?>[config],
        const <String>['roadNamePath'],
      );
      final episodesRaw = firstSelector(
        <Map<String, Object?>?>[config],
        const <String>['episodesPath'],
      );
      final episodeNameRaw = firstSelector(
        <Map<String, Object?>?>[config],
        const <String>['episodeNamePath'],
      );
      final episodeUrlRaw = firstSelector(
        <Map<String, Object?>?>[config],
        const <String>['episodeUrlPath'],
      );
      final episodeIdRaw = firstSelector([config], const ['episodeIdPath']);
      final template = config['episodeUrlTemplate'];
      if (template != null) {
        if (template is! String || template.isEmpty || template.startsWith('//') ||
            RegExp(r'%(?:0[0-9a-f]|1[0-9a-f]|7f|5c)', caseSensitive: false).hasMatch(template) ||
            template.contains('#') || !validateUrlTemplate(template, baseUri) ||
            templatePattern.allMatches(template).any((match) => !const {
              'id', 'episodeId', 'roadIndex', 'roadNumber', 'episodeIndex', 'episodeNumber',
            }.contains(templateVariableName(match)))) {
          reportError('unsafe_url', '分集地址模板无效');
          return null;
        }
        final probe = template.replaceAll(templatePattern, 'x');
        final parsed = Uri.tryParse(probe);
        if (parsed == null || probe.contains('{') || probe.contains('}') ||
            parsed.hasScheme && (!template.toLowerCase().startsWith('https://') ||
                !StreamRuleUrlGuard.isSafeUri(parsed)) ||
            !parsed.hasScheme && (baseUri == null || parsed.hasAuthority) ||
            StreamRuleSafety.hasCredentials(baseUri?.resolve(probe) ?? parsed)) {
          reportError('unsafe_url', '分集地址必须使用固定公开主机或同源相对路径');
          return null;
        }
      }
      final explicit = config['play'] != null || config['episodePage'] != null || isPlayApi;
      if (episodesRaw == null || episodeNameRaw == null ||
          template != null && episodeIdRaw == null ||
          episodeUrlRaw == null && template == null && !explicit ||
          roadsRaw == null && roadNameRaw != null) {
        reportError('missing_selector', '章节 API 字段路径缺失');
        return null;
      }
      final episodeIdPlan = episodeIdRaw == null ? null
          : compileSelector(episodeIdRaw, StreamRuleResponseFormat.api,
          stage: StreamRuleStageKind.chapter, field: 'episodeIdPath');
      final roadsPlan = roadsRaw == null
          ? null
          : compileSelector(roadsRaw, StreamRuleResponseFormat.api,
          stage: StreamRuleStageKind.chapter, field: 'roadsPath');
      final roadNamePlan = roadNameRaw == null
          ? null
          : compileSelector(roadNameRaw, StreamRuleResponseFormat.api,
          stage: StreamRuleStageKind.chapter, field: 'roadNamePath');
      final episodesPlan = compileSelector(episodesRaw, StreamRuleResponseFormat.api,
          stage: StreamRuleStageKind.chapter, field: 'episodesPath');
      final episodeNamePlan = compileSelector(episodeNameRaw, StreamRuleResponseFormat.api,
          stage: StreamRuleStageKind.chapter, field: 'episodeNamePath');
      final episodeUrlPlan = episodeUrlRaw == null ? null
          : compileSelector(episodeUrlRaw, StreamRuleResponseFormat.api,
          stage: StreamRuleStageKind.chapter, field: 'episodeUrlPath');
      if (episodesPlan == null || episodeNamePlan == null) return null;
      if (diagnostics.length != before) return null;
      return CompiledStreamRuleStage(
        kind: StreamRuleStageKind.chapter,
        requestFormat: StreamRuleRequestFormat.api,
        responseFormat: StreamRuleResponseFormat.api,
        urlTemplate: url,
        method: method,
        headers: Map.unmodifiable(headers),
        bodyTemplate: bodyType == StreamRuleBodyType.none ? null : body,
        bodyType: bodyType,
        fieldSelectors: Map.unmodifiable(<String, String>{
          ...(roadNameRaw == null
              ? const <String, String>{}
              : <String, String>{'roadName': roadNamePlan!.source}),
          'episodes': episodesPlan.source,
          'episodeName': episodeNamePlan.source,
          if (episodeUrlRaw != null) 'episodeUrl': episodeUrlPlan!.source,
          if (episodeIdRaw != null) 'episodeId': episodeIdPlan!.source,
        }),
        listSelector: roadsPlan?.source,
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
          episodeIdPlan: episodeIdPlan,
          episodeUrlTemplate: template as String?,
        ),
      );
    }
    if (format == 'delimited') {
      final roadNamesRaw = firstSelector(
        <Map<String, Object?>?>[config],
        const <String>['roadNamesPath'],
      );
      final roadEpisodesRaw = firstSelector(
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
      final roadNamesPlan = compileSelector(roadNamesRaw, StreamRuleResponseFormat.api,
          stage: StreamRuleStageKind.chapter, field: 'roadNamesPath');
      final roadEpisodesPlan = compileSelector(roadEpisodesRaw, StreamRuleResponseFormat.api,
          stage: StreamRuleStageKind.chapter, field: 'roadEpisodesPath');
      if (roadNamesPlan == null || roadEpisodesPlan == null) return null;
      if (diagnostics.length != before) return null;
      return CompiledStreamRuleStage(
        kind: StreamRuleStageKind.chapter,
        requestFormat: StreamRuleRequestFormat.api,
        responseFormat: StreamRuleResponseFormat.api,
        urlTemplate: url,
        method: method,
        headers: Map.unmodifiable(headers),
        bodyTemplate: bodyType == StreamRuleBodyType.none ? null : body,
        bodyType: bodyType,
        fieldSelectors: Map.unmodifiable(<String, String>{
          'roadNames': roadNamesPlan.source,
          'roadEpisodes': roadEpisodesPlan.source,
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

  bool get isPlayApi =>
      castMap(payload['chapterApiConfig']).containsKey('play') ||
      payload['playMode'] is String &&
      (payload['playMode'] as String).trim().toLowerCase() == 'api';

  CompiledStreamRuleStage? compileK1EpisodePage(
    Uri? baseUri,
    Map<String, String> headers,
  ) {
    final chapter = castMap(payload['chapterApiConfig']);
    final combined = chapter.containsKey('play') && chapter.containsKey('episodePage');
    final nested = combined
        ? combineEpisodeRequest(chapter['episodePage'], chapter['play'])
        : chapter['play'];
    final entries = [
      if (chapter.containsKey('play')) nested,
      if (!combined && chapter.containsKey('episodePage')) chapter['episodePage'],
      if (payload.containsKey('playApiConfig')) payload['playApiConfig'],
      if (payload.containsKey('playApi')) payload['playApi'],
    ];
    if (entries.length > 1 || chapter.containsKey('play') &&
        (nested is! Map || payload['playMode'] != null &&
            payload['playMode'].toString().toLowerCase() != 'api')) {
      reportError('invalid_play_api', '请只声明一个有效播放接口');
      return null;
    }
    if (isPlayApi) {
      final raw = nested ?? payload['playApiConfig'] ?? payload['playApi'];
      final config = castMap(raw);
      final steps = raw is List
          ? raw
          : config['steps'] ?? config['requests'] ?? [raw];
      if (steps is! List ||
          steps.isEmpty ||
          steps.length > 6 ||
          steps.any((s) => s is! Map)) {
        reportError('invalid_play_api', '播放 API 需要 1 至 6 个声明式请求');
        return null;
      }
      headers = {...headers};
      if (!mergeHeaders(headers, config['headers'])) return null;
      CompiledStreamRuleStage? next;
      for (final rawStep in steps.reversed) {
        final step = castMap(rawStep);
        final request = step['request'] ?? step;
        if (request is! Map) {
          reportError('invalid_play_api', '播放 API 请求必须为对象');
          return null;
        }
        final stepHeaders = {...headers};
        if (!mergeHeaders(stepHeaders, step['headers'])) return null;
        final response = castMap(step['response']);
        final path = firstSelector(
          [step, response, castMap(request), if (next == null) config],
          const [
            'urlPath',
            'playUrlPath',
            'mediaUrlPath',
            'videoUrlPath',
            'jsonPath',
            'resultPath',
            'path',
          ],
        );
        final selectors = <String, Object>{};
        if (next == null) {
          if (path == null) {
            reportError('missing_selector', '播放 API 缺少媒体地址路径');
            return null;
          }
          selectors['url'] = path;
        } else {
          final bindings =
              step['extract'] ?? response['extract'] ?? step['variables'];
          if (bindings != null && (bindings is! Map || bindings.length > 16)) {
            reportError('invalid_play_api', '播放 API 提取参数无效');
            return null;
          }
          for (final e in castMap(bindings).entries) {
            if (!RegExp(r'^[a-zA-Z_][a-zA-Z_0-9]{0,31}$').hasMatch(e.key) ||
                StreamRuleSafety.isSensitiveKey(e.key) ||
                e.value is! String && e.value is! List) {
              reportError('invalid_play_api', '播放 API 提取参数无效');
              return null;
            }
            selectors[e.key] = e.value!;
          }
          if (path != null) selectors['nextUrl'] = path;
          if (selectors.isEmpty) {
            reportError('missing_selector', '播放 API 中间步骤缺少提取路径');
            return null;
          }
        }
        final plans = <String, StreamRuleFieldPlan>{};
        for (final e in selectors.entries) {
          final plan = compileSelector(
            e.value, StreamRuleResponseFormat.api,
            stage: StreamRuleStageKind.play,
            field: next == null || e.key == 'nextUrl'
                ? 'urlPath' : 'extract[${plans.length}]',
          );
          if (plan == null) return null;
          plans[e.key] = plan;
        }
        next = _compileEpisodeRequest(
          baseUri,
          stepHeaders,
          castMap(request),
          selectors: {for (final e in plans.entries) e.key: e.value.source},
          plans: plans,
          next: next,
        );
        if (next == null) return null;
      }
      return next;
    }
    final episodePageRaw = chapter['episodePage'];
    if (episodePageRaw == null) {
      if (payload['chapterMode']?.toString().toLowerCase() != 'api' ||
          chapter['format']?.toString().trim().toLowerCase() != 'delimited' &&
          chapter['episodeUrlTemplate'] == null && chapter['episodeUrlPath'] == null) {
        return null;
      }
      return _compileEpisodeRequest(baseUri, {...headers}, {'url': '{chapterUrl}'});
    }
    if (episodePageRaw is! Map) {
      reportError('invalid_field', '播放页配置必须为对象');
      return null;
    }
    headers = {...headers};
    final chapterRequest = chapter['request'];
    if (!mergeHeaders(headers, chapter['headers']) ||
        (chapterRequest is Map &&
            !mergeHeaders(headers, chapterRequest['headers']))) {
      return null;
    }
    return _compileEpisodeRequest(baseUri, headers, castMap(episodePageRaw));
  }

  CompiledStreamRuleStage? _compileEpisodeRequest(
    Uri? baseUri,
    Map<String, String> headers,
    Map<String, Object?> episodePage, {
    Map<String, String> selectors = const {},
    Map<String, StreamRuleFieldPlan> plans = const {},
    CompiledStreamRuleStage? next,
  }) {
    if (!mergeHeaders(headers, episodePage['headers'])) return null;
    if (episodePage.containsKey('method') &&
        firstString([episodePage], const ['method']) == null) {
      reportError('invalid_field', '播放请求方法无效');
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
    if (isPlayApi) {
      final probe = url.replaceAll(templatePattern, 'value');
      final placeholder = templatePattern.firstMatch(url);
      final dynamicUrl = placeholder != null && placeholder.group(0) == url;
      if (castMap(payload['chapterApiConfig']).containsKey('play') &&
          (dynamicUrl || url.startsWith('//') ||
              Uri.tryParse(probe)?.hasScheme == true && !url.toLowerCase().startsWith('https://'))) {
        reportError('unsafe_url', '章节播放接口需要固定公开主机或同源相对路径');
        return null;
      }
      if (!dynamicUrl && !validateUrlTemplate(probe, baseUri)) return null;
      if (probe.contains('#') ||
          probe.contains('{') ||
          probe.contains('}') ||
          Uri.tryParse(probe) == null) {
        reportError('unsafe_url', '播放接口地址无效');
        return null;
      }
    }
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
    final contentType = headers.entries
        .where((e) => e.key.toLowerCase() == 'content-type')
        .firstOrNull
        ?.value;
    if (!validateCharset(episodePage)) return null;
    final bodyTypeRaw =
        firstString([episodePage], const ['bodyType', 'contentType']) ??
        contentType;
    var body = episodePage.containsKey('body') ? episodePage['body'] : episodePage['data'];
    final bodyType = compileBody(StreamRuleStageKind.play, method,
        bodyTypeRaw, body, headers);
    if (bodyType == null) return null;
    if (isPlayApi && bodyType == StreamRuleBodyType.json && body != null) {
      if (body is String) {
        try {
          body = jsonDecode(body);
        } on FormatException {
          reportError('invalid_field', 'JSON 请求体模板无效');
          return null;
        }
        if (!validateBodyTemplate(body)) return null;
      }
      if (body is! Map && body is! List) {
        reportError('invalid_field', 'JSON 请求体须为对象或数组');
        return null;
      }
    }
    return CompiledStreamRuleStage(
      kind: StreamRuleStageKind.play,
      nextPlayStage: next,
      requestFormat: StreamRuleRequestFormat.api,
      responseFormat: isPlayApi
          ? StreamRuleResponseFormat.api
          : StreamRuleResponseFormat.xpath,
      urlTemplate: url.startsWith('//') && baseUri != null
          ? '${baseUri.scheme}:$url'
          : url,
      method: method,
      headers: Map.unmodifiable(headers),
      bodyTemplate: bodyType == StreamRuleBodyType.none ? null : body,
      bodyType: bodyType,
      fieldSelectors: Map.unmodifiable(selectors),
      listSelector: null,
      listPlan: null,
      fieldPlans: Map.unmodifiable(plans),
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
