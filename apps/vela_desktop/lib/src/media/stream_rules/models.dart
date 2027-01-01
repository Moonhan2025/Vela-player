import 'dart:convert';

import 'diagnostics.dart';
import 'selectors.dart';
import 'safety.dart';

final class StreamRuleDocument {
  const StreamRuleDocument({
    required this.id,
    required this.version,
    required this.name,
    required this.enabled,
    required this.payload,
    this.baseUrl,
    this.declaredVersion,
    this.description,
    this.author,
    this.extensions = const <String, Object?>{},
  });

  final String id;
  final String version;
  final String name;
  final String? baseUrl;
  final String? declaredVersion;
  final String? description;
  final String? author;
  final bool enabled;
  final Map<String, Object?> payload;
  final Map<String, Object?> extensions;

  Map<String, Object?> toJson() => <String, Object?>{
    'schema': 'vela.stream_rule.v1',
    'id': id,
    'version': version,
    'name': name,
    if (baseUrl != null) 'baseUrl': baseUrl,
    if (declaredVersion != null) 'declaredVersion': declaredVersion,
    'enabled': enabled,
    'rule': payload,
  };

  @override
  String toString() => 'StreamRuleDocument($id, $version)';
}

final class StreamRuleCompileResult {
  const StreamRuleCompileResult({
    required this.compiled,
    required this.diagnostics,
  });

  final CompiledStreamRule? compiled;
  final List<StreamRuleDiagnostic> diagnostics;

  bool get compatible =>
      compiled?.compatible == true &&
      !diagnostics.any((diagnostic) => diagnostic.isError);
}

enum StreamMediaKind { mp4, hls }

final class CompiledStreamRule {
  final bool? multiSources;
  const CompiledStreamRule({
    this.multiSources,
    this.useLegacyParser = false,
    this.adBlocker = true,
    this._validatedPlayApi = false,
    this._webview,
    required this.document,
    required this._stages,
    required this.baseUri,
    required this.diagnostics,
  });

  final bool useLegacyParser;
  final bool adBlocker;
  final bool _validatedPlayApi;
  final bool? _webview;

  bool get preferHttpApi =>
      _validatedPlayApi &&
      stages[StreamRuleStageKind.play]?.responseFormat ==
          StreamRuleResponseFormat.api;

  final StreamRuleDocument document;
  final Map<StreamRuleStageKind, CompiledStreamRuleStage> _stages;
  CompiledStagePlan get stages => CompiledStagePlan(_stages);
  final Uri? baseUri;
  final List<StreamRuleDiagnostic> diagnostics;

  bool get compatible =>
      !diagnostics.any((d) => d.isError) &&
      stages.containsKey(StreamRuleStageKind.search) &&
      stages.containsKey(StreamRuleStageKind.chapter) &&
      (baseUri != null ||
          stages.values.any(
            (s) => Uri.tryParse(s.urlTemplate)?.hasAuthority == true,
          ));

  bool get requiresWebview =>
      compatible &&
      !preferHttpApi &&
      (_webview ??
              StreamRuleSafety.parseSwitch(document.payload['useWebview'])) ==
          true &&
      _hasEntry;

  bool get _hasEntry {
    final chapter = stages[StreamRuleStageKind.chapter];
    return stages.containsKey(StreamRuleStageKind.play) ||
        chapter != null &&
            (chapter.chapterConfig == null ||
                chapter.chapterConfig?.layout ==
                    StreamRuleChapterLayout.xpathRoads ||
                chapter.chapterConfig?.layout ==
                    StreamRuleChapterLayout.itemList);
  }

  bool get playReady =>
      compatible &&
      !requiresWebview &&
      (stages.containsKey(StreamRuleStageKind.play) ||
          stages[StreamRuleStageKind.chapter]?.chapterConfig?.layout ==
              StreamRuleChapterLayout.xpathRoads);

  /// Additional fixed authorities are scoped to the validated API chain.
  Set<String> get declaredPlayHosts {
    final hosts = <String>{};
    final template = stages[StreamRuleStageKind.chapter]?.chapterConfig?.episodeUrlTemplate;
    if (template != null) {
      final uri = Uri.tryParse(template);
      if (uri != null && uri.scheme == 'https' && StreamRuleUrlGuard.isSafeUri(uri)) {
        hosts.add(uri.host.toLowerCase());
      }
    }
    if (!preferHttpApi) return Set.unmodifiable(hosts);
    for (
      var s = stages[StreamRuleStageKind.play];
      s != null;
      s = s.nextPlayStage
    ) {
      final authority = RegExp(
        r'^(?:https:)?//([^/?#]+)',
        caseSensitive: false,
      ).firstMatch(s.urlTemplate)?.group(1);
      if (authority == null ||
          !RegExp(r'^[a-zA-Z0-9.-]+(?::[0-9]+)?$').hasMatch(authority)) {
        continue;
      }
      final uri = Uri.tryParse('https://$authority');
      if (uri != null &&
          StreamRuleUrlGuard.isSafeUri(uri) &&
          !uri.host.endsWith('.')) {
        hosts.add(uri.host.toLowerCase());
      }
    }
    return Set.unmodifiable(hosts);
  }

  bool get canResolve => playReady || requiresWebview;
}

/// Lookup selects a stage entry point. Enumeration visits every request,
/// including follow-up API calls, so both discovery clients see their hosts.
final class CompiledStagePlan {
  const CompiledStagePlan(this.byKind);
  final Map<StreamRuleStageKind, CompiledStreamRuleStage> byKind;

  CompiledStreamRuleStage? operator [](StreamRuleStageKind kind) =>
      byKind[kind];
  bool containsKey(StreamRuleStageKind kind) => byKind.containsKey(kind);
  Iterable<StreamRuleStageKind> get keys => byKind.keys;
  Iterable<CompiledStreamRuleStage> get values sync* {
    for (final initial in byKind.values) {
      for (
        CompiledStreamRuleStage? step = initial;
        step != null;
        step = step.nextPlayStage
      ) {
        yield step;
      }
    }
  }
}

final class StreamRuleChapterConfig {
  static final _unsafeEscape = RegExp(
    r'%(?![0-9a-f]{2})|%(?:25)*(?:0[0-9a-f]|1[0-9a-f]|7f|5c)',
    caseSensitive: false,
  );

  static bool hasUnsafeEscape(String url) => _unsafeEscape.hasMatch(url);

  const StreamRuleChapterConfig({
    required this.layout,
    this.episodeSelectorPlan,
    this.roadNamePlan,
    this.episodesPlan,
    this.episodeNamePlan,
    this.episodeUrlPlan,
    this.episodeIdPlan,
    this.episodeUrlTemplate,
    this.roadNamesPlan,
    this.roadEpisodesPlan,
    this.roadSeparator,
    this.episodeSeparator,
    this.fieldSeparator,
  });

  final StreamRuleChapterLayout layout;
  final StreamRuleFieldPlan? episodeSelectorPlan;
  final StreamRuleFieldPlan? roadNamePlan;
  final StreamRuleFieldPlan? episodesPlan;
  final StreamRuleFieldPlan? episodeNamePlan;
  final StreamRuleFieldPlan? episodeUrlPlan;
  final StreamRuleFieldPlan? episodeIdPlan;
  final String? episodeUrlTemplate;
  final StreamRuleFieldPlan? roadNamesPlan;
  final StreamRuleFieldPlan? roadEpisodesPlan;
  final String? roadSeparator;
  final String? episodeSeparator;
  final String? fieldSeparator;
}

final class StreamRuleChapterRoad {
  const StreamRuleChapterRoad({
    required this.index,
    required this.number,
    required this.name,
    required this.episodes,
  });

  final int index;
  final int number;
  final String name;
  final List<StreamRuleChapter> episodes;
}

enum StreamRuleBodyType { none, json, formUrlEncoded, text, multipart }

final class CompiledStreamRuleStage {
  const CompiledStreamRuleStage({
    required this.kind,
    required this.requestFormat,
    required this.responseFormat,
    required this.urlTemplate,
    required this.method,
    required this.headers,
    required this.bodyTemplate,
    required this.fieldSelectors,
    required this.listSelector,
    required this.listPlan,
    required this.fieldPlans,
    required this.extraPlans,
    this.chapterConfig,
    this.queryTemplate = const <String, Object?>{},
    this.itemUrlTemplate,
    bool formBody = false,
    StreamRuleBodyType? bodyType,
    this.nextPlayStage,
  }) : bodyType = method == 'GET'
           ? StreamRuleBodyType.none
           : bodyType ?? (formBody ? StreamRuleBodyType.formUrlEncoded : StreamRuleBodyType.json);

  final StreamRuleStageKind kind;
  final StreamRuleRequestFormat requestFormat;
  final StreamRuleResponseFormat responseFormat;
  final String urlTemplate;
  final String method;
  final Map<String, String> headers;
  final Object? bodyTemplate;
  final Map<String, String> fieldSelectors;
  final String? listSelector;
  final StreamRuleFieldPlan? listPlan;
  final Map<String, StreamRuleFieldPlan> fieldPlans;
  final Map<String, StreamRuleFieldPlan> extraPlans;
  final StreamRuleChapterConfig? chapterConfig;
  final Map<String, Object?> queryTemplate;
  final String? itemUrlTemplate;
  final StreamRuleBodyType bodyType;
  bool get formBody => bodyType == StreamRuleBodyType.formUrlEncoded;
  final CompiledStreamRuleStage? nextPlayStage;

  Iterable<String> get fieldNames => fieldPlans.keys;

  Iterable<String> get extraFieldNames => extraPlans.keys;
}

final class StreamRuleTransportRequest {
  const StreamRuleTransportRequest({
    required this.stage,
    required this.format,
    required this.method,
    required this.uri,
    required this.headers,
    this.body,
  });

  final StreamRuleStageKind stage;
  final StreamRuleRequestFormat format;
  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final Object? body;

  String? get bodyText {
    final value = body;
    if (value == null) return null;
    if (value is String) return value;
    return jsonEncode(value);
  }

  @override
  String toString() =>
      'StreamRuleTransportRequest(${stage.key}, $method, ${format.name})';
}

final class StreamRuleTransportResponse {
  const StreamRuleTransportResponse({
    required this.statusCode,
    required this.bodyText,
    this.headers = const <String, String>{},
    this.finalUri,
  });

  final int statusCode;
  final String bodyText;
  final Map<String, String> headers;
  final Uri? finalUri;
}

/// Implemented by a later transport layer. The rule adapter only builds
/// requests and parses supplied responses; it never performs network I/O.
abstract interface class StreamRuleTransport {
  Future<StreamRuleTransportResponse> send(StreamRuleTransportRequest request);
}

final class StreamRuleSearchItem {
  const StreamRuleSearchItem({
    required this.name,
    this.url,
    this.source,
    this.id,
    this.cover,
    this.description,
    this.extra = const <String, String>{},
  });

  final String name;
  final Uri? url;
  final String? source;
  final String? id;
  final Uri? cover;
  final String? description;
  final Map<String, String> extra;
}

final class StreamRuleDetail {
  const StreamRuleDetail({
    required this.name,
    this.url,
    this.cover,
    this.description,
    this.extra = const <String, String>{},
  });

  final String? name;
  final Uri? url;
  final Uri? cover;
  final String? description;
  final Map<String, String> extra;
}

final class StreamRuleChapter {
  const StreamRuleChapter({
    required this.name,
    this.url,
    this.rawUrl,
    this.episodeIndex = 0,
    this.sourceSlot,
    this.roadIndex = 0,
    this.roadNumber = 1,
    this.roadName,
    this.id,
    this.extra = const <String, String>{},
  });

  final String name;
  final Uri? url;
  final String? rawUrl;
  final int episodeIndex;

  /// Zero-based slot on this road when filtering shifted the selection index.
  final int? sourceSlot;
  final int roadIndex;
  final int roadNumber;
  final String? roadName;
  final String? id;
  final Map<String, String> extra;
}

final class StreamRulePlayLine {
  const StreamRulePlayLine({
    required this.name,
    required this.url,
    this.id,
    this.extra = const <String, String>{},
  });

  final String name;
  final Uri url;
  final String? id;
  final Map<String, String> extra;
}

final class StreamRuleStageResult {
  const StreamRuleStageResult({
    this.searchItems = const <StreamRuleSearchItem>[],
    this.detail,
    this.chapters = const <StreamRuleChapter>[],
    this.chapterRoads = const <StreamRuleChapterRoad>[],
    this.playLines = const <StreamRulePlayLine>[],
  });

  final List<StreamRuleSearchItem> searchItems;
  final StreamRuleDetail? detail;
  final List<StreamRuleChapter> chapters;
  final List<StreamRuleChapterRoad> chapterRoads;
  final List<StreamRulePlayLine> playLines;
}
