import 'dart:convert';

import 'package:html/parser.dart' as html_parser;
import 'package:xml/xml.dart';

import 'diagnostics.dart';
import 'direct_extract.dart';
import 'dom.dart';
import 'models.dart';
import 'safety.dart';
import 'selectors.dart';
import 'templates.dart';

final class StreamRuleAdapter {
  const StreamRuleAdapter({
    this.onDiagnostic,
    this.preferDirectMedia = false,
    this.maxResponseBytes = 2 * 1024 * 1024,
    this.maxXmlDepth = 32,
    this.maxJsonDepth = 32,
    this.maxResponseNodes = 20000,
    this.maxItems = 500,
    this.maxChapters = 1000,
    this.maxPlayLines = 200,
    this.maxExtractedText = 2048,
  });

  final void Function(StreamRuleDiagnostic)? onDiagnostic;
  final int maxResponseBytes;
  final int maxXmlDepth;
  final int maxJsonDepth;
  final int maxResponseNodes;
  final int maxItems;
  final int maxChapters;
  // Raw rule diagnostics must still report missing selectors. Only playback
  // opts into bypassing them when a validated media URI is available.
  final bool preferDirectMedia;
  final int maxPlayLines;
  final int maxExtractedText;

  static final RegExp _entityDeclaration = RegExp(
    r'<!ENTITY\b',
    caseSensitive: false,
  );
  static final RegExp _systemDoctype = RegExp(
    r'<!DOCTYPE[^>]*\bSYSTEM\b',
    caseSensitive: false,
    dotAll: true,
  );
  static final List<String> _challengeMarkers = <String>[
    'just a moment',
    'checking your browser',
    'cf-chl',
    'challenge-platform',
    'captcha',
    'g-recaptcha',
    'h-captcha',
    'verify you are human',
    '人机验证',
    '安全验证',
    '访问验证',
    '请完成验证',
  ];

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
    if (keyword != null) variables['keyword'] = keyword;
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
      variables['url'] = resolvedDetail.toString();
      variables['detailUrl'] = resolvedDetail.toString();
    }
    return buildRequest(rule, StreamRuleStageKind.chapter, variables);
  }

  StreamRuleTransportRequest buildEpisodePageRequest(
    CompiledStreamRule rule, {
    required String source,
    required StreamRuleChapter chapter,
  }) => buildRequest(rule, StreamRuleStageKind.play, <String, String>{
    'source': source,
    'roadNumber': '${chapter.roadNumber}',
    'roadIndex': '${chapter.roadIndex}',
    'episodeUrl': chapter.rawUrl ?? '',
    'episodeIndex': '${chapter.episodeIndex}',
    'episodeNumber': '${chapter.episodeIndex + 1}',
  });

  StreamRuleTransportRequest buildRequest(
    CompiledStreamRule rule,
    StreamRuleStageKind stageKind,
    Map<String, String> variables,
  ) {
    final stage = rule.stages[stageKind];
    if (stage == null) {
      throw const StreamRuleFormatException('stage_not_compiled');
    }
    final normalizedVariables = <String, String>{
      for (final entry in variables.entries) entry.key: entry.value,
    };
    final urlText = substituteUrl(stage.urlTemplate, normalizedVariables);
    var uri = StreamRuleUrlGuard.resolveUrl(urlText, baseUri: rule.baseUri);
    if (stage.queryTemplate.isNotEmpty) {
      final query = <String, String>{...uri.queryParameters};
      for (final entry in stage.queryTemplate.entries) {
        final value = entry.value;
        final raw = value is String
            ? substituteRaw(value, normalizedVariables)
            : value.toString();
        query[entry.key] = raw;
      }
      uri = uri.replace(queryParameters: query);
    }

    final headers = <String, String>{};
    for (final entry in stage.headers.entries) {
      final value = substituteRaw(entry.value, normalizedVariables);
      try {
        StreamRuleSafety.validateHeader(entry.key, value);
      } on StreamRuleFormatException {
        throw const StreamRuleFormatException('invalid_header');
      }
      headers[entry.key] = value;
    }

    Object? body;
    if (stage.formBody &&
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
        final encoded = body as String;
        if (utf8.encode(encoded).length > 64 * 1024) {
          throw const StreamRuleFormatException('body_too_large');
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
        final encoded = body is String ? body : jsonEncode(body);
        if (utf8.encode(encoded).length > 64 * 1024) {
          throw const StreamRuleFormatException('body_too_large');
        }
        if ((body is Map || body is List) &&
            !headers.keys.any((name) => name.toLowerCase() == 'content-type')) {
          headers['Content-Type'] = 'application/json; charset=utf-8';
        }
      }
    }

    return StreamRuleTransportRequest(
      stage: stageKind,
      format: stage.requestFormat,
      method: stage.method,
      uri: uri,
      headers: Map.unmodifiable(headers),
      body: body,
    );
  }

  StreamRuleStageResult parseResponse(
    CompiledStreamRule rule,
    StreamRuleStageKind stageKind,
    StreamRuleTransportResponse response,
  ) {
    return switch (stageKind) {
      StreamRuleStageKind.search => StreamRuleStageResult(
        searchItems: parseSearchResponse(rule, response),
      ),
      StreamRuleStageKind.detail => StreamRuleStageResult(
        detail: parseDetailResponse(rule, response),
      ),
      StreamRuleStageKind.chapter => _chapterStageResult(rule, response),
      StreamRuleStageKind.play => StreamRuleStageResult(
        playLines: parsePlayResponse(rule, response),
      ),
    };
  }

  StreamRuleStageResult _chapterStageResult(
    CompiledStreamRule rule,
    StreamRuleTransportResponse response,
  ) {
    final roads = parseChapterRoadsResponse(rule, response);
    return StreamRuleStageResult(
      chapters: List.unmodifiable(<StreamRuleChapter>[
        for (final road in roads) ...road.episodes,
      ]),
      chapterRoads: roads,
    );
  }

  List<StreamRuleSearchItem> parseSearchResponse(
    CompiledStreamRule rule,
    StreamRuleTransportResponse response, {
    void Function(({int nodes, int missingName, int missingLink, int unsafe}))?
    onStats,
  }) {
    final stage = _stage(rule, StreamRuleStageKind.search);
    final document = _parseDocument(stage, response);
    final baseUri = _baseUriFor(rule, response);
    final contexts = _extractContexts(document, stage);
    if (contexts.length > maxItems) {
      throw const StreamRuleFormatException('too_many_items');
    }
    final items = <StreamRuleSearchItem>[];
    var missingName = 0, missingLink = 0, unsafe = 0;
    for (final context in contexts) {
      var hasName = false;
      try {
        final name = _requireText(
          _cleanText(_extract(document, stage.fieldPlans['name'], context)),
        );
        hasName = true;
        final source = _cleanOptional(
          _extract(document, stage.fieldPlans['source'], context),
        );
        Uri? url;
        if (stage.fieldPlans['url'] != null) {
          url = StreamRuleUrlGuard.resolveUrl(
            _requireRaw(
              _extract(
                document,
                stage.fieldPlans['url'],
                context,
                urlAsHref: true,
              ),
            ),
            baseUri: baseUri,
          );
        } else if (stage.fieldPlans['source'] != null) {
          final requiredSource = _requireText(source);
          if (stage.itemUrlTemplate != null) {
            final template = substituteUrl(
              stage.itemUrlTemplate!,
              <String, String>{'source': requiredSource},
            );
            url = StreamRuleUrlGuard.resolveUrl(template, baseUri: baseUri);
          } else {
            final parsed = Uri.tryParse(requiredSource);
            if (parsed != null &&
                (parsed.hasScheme ||
                    requiredSource.startsWith('/') ||
                    requiredSource.contains('/'))) {
              try {
                url = StreamRuleUrlGuard.resolveUrl(
                  requiredSource,
                  baseUri: baseUri,
                );
              } on StreamRuleFormatException {
                url = null;
              }
            }
          }
        }
        final coverRaw = _extract(
          document,
          stage.fieldPlans['cover'],
          context,
          urlAsHref: true,
        );
        final description = _cleanText(
          _extract(document, stage.fieldPlans['description'], context),
        );
        final id = _cleanOptional(
          _extract(document, stage.fieldPlans['id'], context),
        );
        items.add(
          StreamRuleSearchItem(
            name: name,
            url: url,
            source: source,
            id: id ?? source,
            cover: _resolveOptionalUrl(coverRaw, baseUri),
            description: description,
            extra: _extractExtras(document, stage, context),
          ),
        );
      } on StreamRuleFormatException catch (error) {
        if (error.code != 'missing_field') {
          unsafe++;
        } else if (!hasName) {
          missingName++;
        } else {
          missingLink++;
        }
      }
    }
    onStats?.call((
      nodes: contexts.length,
      missingName: missingName,
      missingLink: missingLink,
      unsafe: unsafe,
    ));
    return List.unmodifiable(items);
  }

  StreamRuleDetail parseDetailResponse(
    CompiledStreamRule rule,
    StreamRuleTransportResponse response,
  ) {
    final stage = _stage(rule, StreamRuleStageKind.detail);
    final document = _parseDocument(stage, response);
    final baseUri = _baseUriFor(rule, response);
    final Object? context;
    if (stage.listPlan != null) {
      final contexts = _extractContexts(document, stage);
      if (contexts.isEmpty) {
        throw const StreamRuleFormatException('item_not_found');
      }
      context = contexts.first;
    } else {
      context = document.rootContext;
    }
    final urlRaw = _extract(document, stage.fieldPlans['url'], context);
    final coverRaw = _extract(document, stage.fieldPlans['cover'], context);
    return StreamRuleDetail(
      name: _cleanText(_extract(document, stage.fieldPlans['name'], context)),
      url: urlRaw == null || urlRaw.trim().isEmpty
          ? null
          : StreamRuleUrlGuard.resolveUrl(urlRaw, baseUri: baseUri),
      cover: _resolveOptionalUrl(coverRaw, baseUri),
      description: _cleanText(
        _extract(document, stage.fieldPlans['description'], context),
      ),
      extra: _extractExtras(document, stage, context),
    );
  }

  List<StreamRuleChapter> parseChapterResponse(
    CompiledStreamRule rule,
    StreamRuleTransportResponse response,
  ) {
    final roads = parseChapterRoadsResponse(rule, response);
    return List.unmodifiable(<StreamRuleChapter>[
      for (final road in roads) ...road.episodes,
    ]);
  }

  List<StreamRuleChapterRoad> parseChapterRoadsResponse(
    CompiledStreamRule rule,
    StreamRuleTransportResponse response,
  ) {
    final stage = _stage(rule, StreamRuleStageKind.chapter);
    final document = _parseDocument(stage, response);
    final baseUri = _baseUriFor(rule, response);
    final config = stage.chapterConfig;
    if (config == null) {
      return _parseLegacyChapterRoads(document, stage, baseUri);
    }
    final roads = switch (config.layout) {
      StreamRuleChapterLayout.itemList => _parseLegacyChapterRoads(
        document,
        stage,
        baseUri,
      ),
      StreamRuleChapterLayout.xpathRoads => _parseXPathChapterRoads(
        document,
        stage,
        config,
        baseUri,
      ),
      StreamRuleChapterLayout.apiNested => _parseApiNestedChapterRoads(
        document,
        stage,
        config,
        baseUri,
      ),
      StreamRuleChapterLayout.apiDelimited => _parseApiDelimitedChapterRoads(
        document,
        config,
        baseUri,
      ),
    };
    // The declaration is a hint. Do not discard usable fallback roads.
    if (rule.multiSources != null && rule.multiSources != (roads.length > 1)) {
      onDiagnostic?.call(
        const StreamRuleDiagnostic(
          code: 'road_count_mismatch',
          message: '实际线路数量与规则声明不符',
          severity: StreamRuleDiagnosticSeverity.warning,
        ),
      );
    }
    return roads;
  }

  void _reportChapter(StreamRuleFormatException error, int index) {
    onDiagnostic?.call(
      StreamRuleDiagnostic(
        code: error.code,
        message: '已跳过第 $index 条无效章节',
        severity: StreamRuleDiagnosticSeverity.warning,
      ),
    );
  }

  List<StreamRuleChapterRoad> _parseLegacyChapterRoads(
    ExtractionDocument document,
    CompiledStreamRuleStage stage,
    Uri? baseUri,
  ) {
    final contexts = _extractContexts(document, stage);
    if (contexts.length > maxChapters) {
      throw const StreamRuleFormatException('too_many_chapters');
    }
    final chapters = <StreamRuleChapter>[];
    for (final (index, context) in contexts.indexed) {
      try {
        final name = _requireText(
          _cleanText(_extract(document, stage.fieldPlans['name'], context)),
        );
        final rawUrl = _extract(
          document,
          stage.fieldPlans['url'],
          context,
          urlAsHref: true,
        );
        chapters.add(
          _makeChapter(
            episodeIndex: chapters.length,
            name: name,
            rawUrl: _requireRaw(rawUrl),
            baseUri: baseUri,
            roadIndex: 0,
            roadNumber: 1,
            id: _cleanOptional(
              _extract(document, stage.fieldPlans['id'], context),
            ),
            extra: _extractExtras(document, stage, context),
          ),
        );
      } on StreamRuleFormatException catch (error) {
        if (stage.responseFormat != StreamRuleResponseFormat.xpath) rethrow;
        _reportChapter(error, index + 1);
      }
    }
    return <StreamRuleChapterRoad>[
      StreamRuleChapterRoad(
        index: 0,
        number: 1,
        name: '',
        episodes: List.unmodifiable(chapters),
      ),
    ];
  }

  List<StreamRuleChapterRoad> _parseXPathChapterRoads(
    ExtractionDocument document,
    CompiledStreamRuleStage stage,
    StreamRuleChapterConfig config,
    Uri? baseUri,
  ) {
    final roadsPlan = stage.listPlan;
    final episodePlan = config.episodeSelectorPlan;
    if (roadsPlan == null || episodePlan == null) {
      throw const StreamRuleFormatException('stage_not_compiled');
    }
    final roadContexts = document.selectList(roadsPlan);
    if (roadContexts.length > maxChapters) {
      throw const StreamRuleFormatException('too_many_chapters');
    }
    var totalEpisodes = 0;
    final roads = <StreamRuleChapterRoad>[];
    for (var roadIndex = 0; roadIndex < roadContexts.length; roadIndex++) {
      final roadContext = roadContexts[roadIndex];
      final roadName = _xpathRoadName(roadContext);
      final episodeNodes = document.selectListFrom(episodePlan, roadContext);
      final episodes = <StreamRuleChapter>[];
      for (final node in episodeNodes) {
        totalEpisodes += 1;
        if (totalEpisodes > maxChapters) {
          throw const StreamRuleFormatException('too_many_chapters');
        }
        try {
          final String rawName;
          final String rawUrl;
          if (node is DomNode) {
            final element = node.isElement ? node : node.parent;
            final label = element?.rawValue.trim() ?? '';
            rawName = label.isEmpty
                ? (element?.attribute('title') ?? '')
                : label;
            rawUrl = node.isElement
                ? [
                    node.attribute('href'),
                    node.attribute('src'),
                    node.attribute('data-src'),
                  ].whereType<String>().firstWhere(
                    (s) => s.trim().isNotEmpty,
                    orElse: () => node.rawValue,
                  )
                : node.rawValue;
          } else {
            rawName = node?.toString() ?? '';
            rawUrl = rawName;
          }
          final name = _requireText(_cleanText(rawName));
          episodes.add(
            _makeChapter(
              episodeIndex: episodes.length,
              name: name,
              rawUrl: _requireRaw(rawUrl),
              baseUri: baseUri,
              roadIndex: roadIndex,
              roadNumber: roadIndex + 1,
              roadName: roadName.isEmpty ? null : roadName,
            ),
          );
        } on StreamRuleFormatException catch (error) {
          _reportChapter(error, totalEpisodes);
        }
      }
      roads.add(
        StreamRuleChapterRoad(
          index: roadIndex,
          number: roadIndex + 1,
          name: roadName,
          episodes: List.unmodifiable(episodes),
        ),
      );
    }
    return List.unmodifiable(roads);
  }

  List<StreamRuleChapterRoad> _parseApiNestedChapterRoads(
    ExtractionDocument document,
    CompiledStreamRuleStage stage,
    StreamRuleChapterConfig config,
    Uri? baseUri,
  ) {
    final roadsPlan = stage.listPlan;
    final episodesPlan = config.episodesPlan;
    final roadNamePlan = config.roadNamePlan;
    final episodeNamePlan = config.episodeNamePlan;
    final episodeUrlPlan = config.episodeUrlPlan;
    final flatEpisodes = roadsPlan == null && roadNamePlan == null;
    if (episodesPlan == null ||
        episodeNamePlan == null ||
        episodeUrlPlan == null ||
        (!flatEpisodes && (roadsPlan == null || roadNamePlan == null))) {
      throw const StreamRuleFormatException('stage_not_compiled');
    }
    final roadContexts = flatEpisodes
        ? const <Object?>[null]
        : document.selectList(roadsPlan!);
    if (roadContexts.length > maxChapters) {
      throw const StreamRuleFormatException('too_many_chapters');
    }
    var totalEpisodes = 0;
    final roads = <StreamRuleChapterRoad>[];
    for (var roadIndex = 0; roadIndex < roadContexts.length; roadIndex++) {
      final roadContext = roadContexts[roadIndex];
      final roadName = flatEpisodes
          ? ''
          : _cleanText(_extract(document, roadNamePlan, roadContext)) ?? '';
      final episodeContexts = document.selectListFrom(
        episodesPlan,
        roadContext,
      );
      final episodes = <StreamRuleChapter>[];
      for (final episodeContext in episodeContexts) {
        totalEpisodes += 1;
        if (totalEpisodes > maxChapters) {
          throw const StreamRuleFormatException('too_many_chapters');
        }
        final name = _requireText(
          _cleanText(_extract(document, episodeNamePlan, episodeContext)),
        );
        final rawUrl = _requireRaw(
          _extract(document, episodeUrlPlan, episodeContext),
        );
        episodes.add(
          _makeChapter(
            episodeIndex: episodes.length,
            name: name,
            rawUrl: rawUrl,
            baseUri: baseUri,
            roadIndex: roadIndex,
            roadNumber: roadIndex + 1,
            roadName: roadName.isEmpty ? null : roadName,
          ),
        );
      }
      roads.add(
        StreamRuleChapterRoad(
          index: roadIndex,
          number: roadIndex + 1,
          name: roadName,
          episodes: List.unmodifiable(episodes),
        ),
      );
    }
    return List.unmodifiable(roads);
  }

  List<StreamRuleChapterRoad> _parseApiDelimitedChapterRoads(
    ExtractionDocument document,
    StreamRuleChapterConfig config,
    Uri? baseUri,
  ) {
    final roadNamesPlan = config.roadNamesPlan;
    final roadEpisodesPlan = config.roadEpisodesPlan;
    final roadSeparator = config.roadSeparator;
    final episodeSeparator = config.episodeSeparator;
    final fieldSeparator = config.fieldSeparator;
    if (roadNamesPlan == null ||
        roadEpisodesPlan == null ||
        roadSeparator == null ||
        episodeSeparator == null ||
        fieldSeparator == null) {
      throw const StreamRuleFormatException('stage_not_compiled');
    }
    final namesValue = document.selectRootValue(roadNamesPlan);
    final episodesValue = document.selectRootValue(roadEpisodesPlan);
    if (episodesValue == null) {
      throw const StreamRuleFormatException('missing_field');
    }
    List<String> splitSegments(Object? value) {
      if (value == null) return const <String>[];
      if (value is String) return value.split(roadSeparator);
      if (value is List) {
        return <String>[
          for (final item in value)
            if (item == null) '' else item.toString(),
        ];
      }
      return <String>[value.toString()];
    }

    final roadNames = splitSegments(namesValue);
    final roadEpisodes = splitSegments(episodesValue);
    if (roadEpisodes.length == 1 &&
        roadEpisodes.first.isEmpty &&
        roadNames.every((name) => name.isEmpty)) {
      return const <StreamRuleChapterRoad>[];
    }
    final roadCount = roadNames.length > roadEpisodes.length
        ? roadNames.length
        : roadEpisodes.length;
    if (roadCount > maxChapters) {
      throw const StreamRuleFormatException('too_many_chapters');
    }
    var totalEpisodes = 0;
    final roads = <StreamRuleChapterRoad>[];
    for (var roadIndex = 0; roadIndex < roadCount; roadIndex++) {
      final roadName = roadIndex < roadNames.length
          ? (_cleanText(roadNames[roadIndex]) ?? '')
          : '';
      final rawRoad = roadIndex < roadEpisodes.length
          ? roadEpisodes[roadIndex]
          : '';
      final episodes = <StreamRuleChapter>[];
      if (rawRoad.isNotEmpty) {
        for (final segment in rawRoad.split(episodeSeparator)) {
          if (segment.isEmpty) continue;
          totalEpisodes += 1;
          if (totalEpisodes > maxChapters) {
            throw const StreamRuleFormatException('too_many_chapters');
          }
          final parts = segment.split(fieldSeparator);
          final rawName = parts.isNotEmpty ? parts[0] : '';
          final rawUrl = parts.length > 1 ? parts[1] : rawName;
          final name = _requireText(_cleanText(rawName));
          episodes.add(
            _makeChapter(
              episodeIndex: episodes.length,
              name: name,
              rawUrl: _requireRaw(rawUrl),
              baseUri: baseUri,
              roadIndex: roadIndex,
              roadNumber: roadIndex + 1,
              roadName: roadName.isEmpty ? null : roadName,
            ),
          );
        }
      }
      roads.add(
        StreamRuleChapterRoad(
          index: roadIndex,
          number: roadIndex + 1,
          name: roadName,
          episodes: List.unmodifiable(episodes),
        ),
      );
    }
    return List.unmodifiable(roads);
  }

  StreamRuleChapter _makeChapter({
    required int episodeIndex,
    required String name,
    required String rawUrl,
    required Uri? baseUri,
    required int roadIndex,
    required int roadNumber,
    String? roadName,
    String? id,
    Map<String, String> extra = const <String, String>{},
  }) {
    final trimmed = _requireRaw(rawUrl);
    final hasScheme = RegExp(r'^[A-Za-z][A-Za-z0-9+.-]*:').hasMatch(trimmed);
    String normalized = trimmed;
    if (!hasScheme) {
      if (RegExp(r'[\x00-\x1f\x7f\\<>"]').hasMatch(trimmed)) {
        throw const StreamRuleFormatException('unsafe_url');
      }
      normalized = trimmed.replaceAll(' ', '%20');
    }
    return StreamRuleChapter(
      episodeIndex: episodeIndex,
      name: name,
      url: StreamRuleUrlGuard.resolveUrl(normalized, baseUri: baseUri),
      rawUrl: trimmed,
      roadIndex: roadIndex,
      roadNumber: roadNumber,
      roadName: roadName,
      id: id,
      extra: extra,
    );
  }

  String _xpathRoadName(Object? context) {
    if (context is! DomNode || !context.isElement) return '';
    for (final attribute in const <String>[
      'data-road',
      'road',
      'title',
      'name',
      'label',
    ]) {
      final value = context.attribute(attribute);
      if (value != null && value.trim().isNotEmpty) {
        return _cleanText(value) ?? '';
      }
    }
    for (final element in domDescendantElements(context, includeSelf: false)) {
      final local = element.name.toLowerCase();
      if (local == 'h1' ||
          local == 'h2' ||
          local == 'h3' ||
          local == 'h4' ||
          local == 'h5' ||
          local == 'h6') {
        final text = _cleanText(element.rawValue);
        if (text != null && text.isNotEmpty) return text;
      }
    }
    return '';
  }

  Uri? directMediaUri(StreamRuleTransportResponse response, {Uri? baseUri}) {
    final body = response.bodyText;
    if (response.statusCode < 200 ||
        response.statusCode >= 300 ||
        body.length > maxResponseBytes ||
        utf8.encode(body).length > maxResponseBytes ||
        _isChallenge(response.headers, body) ||
        _entityDeclaration.hasMatch(body) ||
        _systemDoctype.hasMatch(body)) {
      return null;
    }
    // A single-URL shortcut would discard the rest of a mixed page.
    // Leave that page intact for the playback resolver's candidate pass.
    if (!preferDirectMedia && RegExp(
      r'<(?:video|source|iframe)\b', caseSensitive: false,
    ).hasMatch(body) && RegExp(r'<script\b',caseSensitive:false).hasMatch(body)) {
      return null;
    }
    return extractDirectMedia(body, response.finalUri ?? baseUri);
  }

  List<StreamRulePlayLine> parsePlayResponse(
    CompiledStreamRule rule,
    StreamRuleTransportResponse response,
  ) {
    final stage = _stage(rule, StreamRuleStageKind.play);
    final direct = preferDirectMedia
        ? directMediaUri(response, baseUri: rule.baseUri)
        : null;
    if (direct != null && maxPlayLines > 0) {
      return List.unmodifiable([StreamRulePlayLine(name: '默认', url: direct)]);
    }
    final document = _parseDocument(stage, response);
    final baseUri = _baseUriFor(rule, response);
    final contexts = _extractContexts(document, stage);
    if (contexts.length > maxPlayLines) {
      throw const StreamRuleFormatException('too_many_lines');
    }
    final lines = <StreamRulePlayLine>[];
    for (final context in contexts) {
      final name = _requireText(
        _cleanText(_extract(document, stage.fieldPlans['name'], context)),
      );
      final url = StreamRuleUrlGuard.resolveMediaUrl(
        _requireRaw(_extract(document, stage.fieldPlans['url'], context)),
        baseUri: baseUri,
      );
      lines.add(
        StreamRulePlayLine(
          name: name,
          url: url,
          id: _cleanOptional(
            _extract(document, stage.fieldPlans['id'], context),
          ),
          extra: _extractExtras(document, stage, context),
        ),
      );
    }
    return List.unmodifiable(lines);
  }

  CompiledStreamRuleStage _stage(
    CompiledStreamRule rule,
    StreamRuleStageKind kind,
  ) {
    final stage = rule.stages[kind];
    if (stage == null) {
      throw const StreamRuleFormatException('stage_not_compiled');
    }
    return stage;
  }

  ExtractionDocument _parseDocument(
    CompiledStreamRuleStage stage,
    StreamRuleTransportResponse response,
  ) {
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw const StreamRuleFormatException('http_status');
    }
    final body = response.bodyText;
    if (utf8.encode(body).length > maxResponseBytes) {
      throw const StreamRuleFormatException('response_too_large');
    }
    if (_isChallenge(response.headers, body)) {
      throw const StreamRuleFormatException('challenge_detected');
    }
    if (stage.responseFormat == StreamRuleResponseFormat.xpath) {
      final mime = response.headers.entries
          .where((e) => e.key.toLowerCase() == 'content-type')
          .firstOrNull
          ?.value
          .split(';')
          .first
          .trim()
          .toLowerCase();
      final xml =
          mime?.endsWith('xml') == true || body.trimLeft().startsWith('<?xml');
      final html =
          !xml &&
          (mime == 'text/html' ||
              RegExp(
                r'^\s*(?:<!doctype\s+html\b|<html\b|<body\b|<head\b)',
                caseSensitive: false,
              ).hasMatch(body));
      return ExtractionDocument.dom(_parseMarkup(body, html: html));
    }
    return ExtractionDocument.json(_parseJson(body));
  }

  DomNode _parseMarkup(String body, {required bool html}) {
    if (_entityDeclaration.hasMatch(body) || _systemDoctype.hasMatch(body)) {
      throw const StreamRuleFormatException('external_entity_rejected');
    }
    DomNode? document;
    try {
      if (!html) document = domNodeFromXml(XmlDocument.parse(body));
    } catch (_) {
      document = null;
    }
    if (document == null) {
      try {
        document = domNodeFromHtml(html_parser.parse(body));
      } catch (_) {
        throw const StreamRuleFormatException('invalid_xml');
      }
    }
    validateDomTree(
      document,
      maxDepth: maxXmlDepth,
      maxNodes: maxResponseNodes,
    );
    return document;
  }

  Object? _parseJson(String body) {
    final Object? value;
    try {
      value = jsonDecode(body);
    } catch (_) {
      throw const StreamRuleFormatException('invalid_json');
    }
    final stack = <(Object?, int)>[(value, 1)];
    var nodes = 0;
    while (stack.isNotEmpty) {
      final (current, depth) = stack.removeLast();
      if (depth > maxJsonDepth) {
        throw const StreamRuleFormatException('json_depth_exceeded');
      }
      nodes += 1;
      if (nodes > maxResponseNodes) {
        throw const StreamRuleFormatException('json_node_limit');
      }
      if (current is Map) {
        for (final entry in current.entries) {
          stack.add((entry.value, depth + 1));
        }
      } else if (current is List) {
        for (final item in current) {
          stack.add((item, depth + 1));
        }
      }
    }
    return value;
  }

  bool _isChallenge(Map<String, String> headers, String body) {
    for (final entry in headers.entries) {
      final name = entry.key.toLowerCase();
      final value = entry.value.toLowerCase();
      if ((name == 'cf-mitigated' || name == 'x-challenge') &&
          value.contains('challenge')) {
        return true;
      }
    }
    final lower = body.toLowerCase();
    return _challengeMarkers.any((marker) => lower.contains(marker));
  }

  Uri? _baseUriFor(
    CompiledStreamRule rule,
    StreamRuleTransportResponse response,
  ) {
    final finalUri = response.finalUri;
    if (finalUri != null && StreamRuleUrlGuard.isSafeUri(finalUri)) {
      return finalUri;
    }
    return rule.baseUri;
  }

  List<Object?> _extractContexts(
    ExtractionDocument document,
    CompiledStreamRuleStage stage,
  ) {
    final plan = stage.listPlan;
    if (plan == null) {
      return <Object?>[document.rootContext];
    }
    return document.selectList(plan);
  }

  String? _extract(
    ExtractionDocument document,
    StreamRuleFieldPlan? plan,
    Object? context, {
    bool urlAsHref = false,
  }) {
    if (plan == null) return null;
    return document.selectField(plan, context, urlAsHref: urlAsHref);
  }

  Map<String, String> _extractExtras(
    ExtractionDocument document,
    CompiledStreamRuleStage stage,
    Object? context,
  ) {
    if (stage.extraPlans.isEmpty) return const <String, String>{};
    final extras = <String, String>{};
    for (final entry in stage.extraPlans.entries) {
      final raw = document.selectField(entry.value, context);
      final cleaned = _cleanOptional(raw);
      if (cleaned != null) extras[entry.key] = cleaned;
    }
    return Map.unmodifiable(extras);
  }

  String? _cleanOptional(String? raw) {
    if (raw == null) return null;
    final trimmed = raw
        .replaceAll(RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]'), '')
        .trim();
    if (trimmed.isEmpty) return null;
    if (trimmed.length > maxExtractedText) {
      throw const StreamRuleFormatException('text_too_long');
    }
    return trimmed;
  }

  String? _cleanText(String? raw) {
    if (raw == null) return null;
    final cleaned = raw
        .replaceAll('\u00A0', ' ')
        .replaceAll(RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (cleaned.isEmpty) return null;
    if (cleaned.length > maxExtractedText) {
      throw const StreamRuleFormatException('text_too_long');
    }
    return cleaned;
  }

  String _requireText(String? value) {
    if (value == null || value.isEmpty) {
      throw const StreamRuleFormatException('missing_field');
    }
    return value;
  }

  String _requireRaw(String? value) {
    final trimmed = (value ?? '').trim();
    if (trimmed.isEmpty) {
      throw const StreamRuleFormatException('missing_field');
    }
    if (trimmed.length > StreamRuleUrlGuard.maxUrlLength) {
      throw const StreamRuleFormatException('unsafe_url');
    }
    return trimmed;
  }

  Uri? _resolveOptionalUrl(String? raw, Uri? baseUri) {
    final trimmed = (raw ?? '').trim();
    if (trimmed.isEmpty) return null;
    try {
      return StreamRuleUrlGuard.resolveUrl(trimmed, baseUri: baseUri);
    } on StreamRuleFormatException {
      return null;
    }
  }
}
