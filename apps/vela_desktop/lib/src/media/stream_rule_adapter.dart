import 'dart:convert';

import 'package:html/dom.dart' as html_dom;
import 'package:html/parser.dart' as html_parser;
import 'package:xml/xml.dart';

enum StreamRuleStageKind { search, detail, chapter, play }

extension StreamRuleStageKindKey on StreamRuleStageKind {
  String get key => switch (this) {
        StreamRuleStageKind.search => 'search',
        StreamRuleStageKind.detail => 'detail',
        StreamRuleStageKind.chapter => 'chapter',
        StreamRuleStageKind.play => 'play',
      };
}

enum StreamRuleRequestFormat { xpath, api }

enum StreamRuleResponseFormat { xpath, api }

final RegExp _templatePattern = RegExp(
  r'\{\{\s*([A-Za-z_][A-Za-z0-9_]*)\s*\}\}|\{([A-Za-z_][A-Za-z0-9_]*)\}|(?<![A-Za-z0-9._%+-])@([A-Za-z_][A-Za-z0-9_]*)',
);

String _templateVariableName(Match match) =>
    match.group(1) ?? match.group(2) ?? match.group(3)!;

enum StreamRuleDiagnosticSeverity { warning, error }

enum StreamRuleChapterLayout { itemList, xpathRoads, apiNested, apiDelimited }

final class StreamRuleDiagnostic {
  const StreamRuleDiagnostic({
    required this.code,
    required this.message,
    this.severity = StreamRuleDiagnosticSeverity.error,
  });

  final String code;
  final String message;
  final StreamRuleDiagnosticSeverity severity;

  bool get isError => severity == StreamRuleDiagnosticSeverity.error;

  Map<String, Object?> toJson() => <String, Object?>{
        'code': code,
        'message': message,
        'severity': severity.name,
      };

  @override
  String toString() => 'StreamRuleDiagnostic($code)';
}

final class StreamRuleFormatException implements FormatException {
  const StreamRuleFormatException(this.code, [this.message = '']);

  final String code;

  @override
  final String message;

  @override
  dynamic get source => null;

  @override
  int? get offset => null;

  @override
  String toString() => 'StreamRuleFormatException($code)';
}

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
      compiled != null && !diagnostics.any((diagnostic) => diagnostic.isError);
}

enum StreamMediaKind { mp4, hls }

final class CompiledStreamRule {
  const CompiledStreamRule({
    required this.document,
    required this.stages,
    required this.baseUri,
    required this.diagnostics,
  });

  final StreamRuleDocument document;
  final Map<StreamRuleStageKind, CompiledStreamRuleStage> stages;
  final Uri? baseUri;
  final List<StreamRuleDiagnostic> diagnostics;

  bool get compatible => true;

  bool get requiresWebview => document.payload['useWebview'] == true;

  bool get playReady {
    if (requiresWebview) return false;
    if (!stages.containsKey(StreamRuleStageKind.search)) return false;
    if (stages.containsKey(StreamRuleStageKind.play)) return true;
    return stages[StreamRuleStageKind.chapter]?.chapterConfig?.layout ==
        StreamRuleChapterLayout.xpathRoads;
  }
}

final class StreamRuleChapterConfig {
  const StreamRuleChapterConfig({
    required this.layout,
    this.episodeSelectorPlan,
    this.roadNamePlan,
    this.episodesPlan,
    this.episodeNamePlan,
    this.episodeUrlPlan,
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
    this.formBody = false,
  });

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
  final bool formBody;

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
    this.roadIndex = 0,
    this.roadNumber = 1,
    this.roadName,
    this.id,
    this.extra = const <String, String>{},
  });

  final String name;
  final Uri? url;
  final String? rawUrl;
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

abstract final class StreamRuleSafety {
  static final RegExp _sensitiveQuery = RegExp(
    r'[?&](?:token|access_token|refresh_token|api_?key|password|passwd|secret|signature|sig|auth|cookie)=[^&#\s]+',
    caseSensitive: false,
  );
  static final RegExp _userInfoUrl = RegExp(r'://[^/\s@]+@');
  static final RegExp _jwt = RegExp(
    r'\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{4,}\b',
  );
  static final RegExp _privateKey = RegExp(
    r'-----BEGIN [A-Z ]*PRIVATE KEY-----',
  );
  static final RegExp _headerBearer = RegExp(
    r'^\s*(?:bearer|basic)\s+\S{4,}',
    caseSensitive: false,
  );
  static final RegExp _cookieLikeHeader = RegExp(
    r'(?:^|;\s*)(?:session(?:id)?|token|auth|password|secret|sid|csrftoken)\s*=',
    caseSensitive: false,
  );
  static final RegExp _dangerousValue = RegExp(
    r'(?:javascript\s*:|vbscript\s*:|data\s*:\s*text/html|file\s*:|<script\b|document\.cookie|\beval\s*\()',
    caseSensitive: false,
  );
  static final RegExp _headerName = RegExp(r'^[A-Za-z0-9-]{1,64}$');
  static final RegExp _controlOrBreak = RegExp(r'[\x00-\x1f\x7f]');

  static const Set<String> _forbiddenHeaders = <String>{
    'host',
    'content-length',
    'transfer-encoding',
    'connection',
    'proxy-connection',
    'upgrade',
    'te',
    'trailer',
    'cookie',
    'set-cookie',
    'authorization',
    'proxy-authorization',
    'x-api-key',
  };

  static const Set<String> _dangerousKeyTokens = <String>{
    'script',
    'scripts',
    'javascript',
    'eval',
    'exec',
    'execute',
    'command',
    'commands',
    'cmd',
    'shell',
    'powershell',
    'bash',
    'plugin',
    'plugins',
    'function',
    'functions',
    'sourcecode',
    'inject',
    'injection',
    'hook',
    'hooks',
  };

  static const Set<String> _dangerousKeyExact = <String>{
    'code',
    'expression',
  };

  static List<String> _keyTokens(String key) {
    final spaced = key.replaceAllMapped(
      RegExp(r'([a-z0-9])([A-Z])'),
      (match) => '${match[1]}_${match[2]}',
    );
    return spaced
        .toLowerCase()
        .split(RegExp(r'[^a-z0-9]+'))
        .where((token) => token.isNotEmpty)
        .toList(growable: false);
  }

  static bool isSensitiveKey(String key) {
    final tokens = _keyTokens(key);
    if (tokens.isEmpty) return false;
    const single = <String>{
      'authorization',
      'cookie',
      'cookies',
      'password',
      'passwd',
      'secret',
      'secrets',
      'token',
      'tokens',
      'apikey',
      'apikeys',
      'credential',
      'credentials',
      'auth',
      'bearer',
      'sessionid',
      'signature',
      'jwt',
    };
    for (final token in tokens) {
      if (single.contains(token)) return true;
    }
    for (var i = 0; i + 1 < tokens.length; i++) {
      final pair = '${tokens[i]}${tokens[i + 1]}';
      if (pair == 'apikey' ||
          pair == 'accesstoken' ||
          pair == 'refreshtoken' ||
          pair == 'idtoken' ||
          pair == 'clientsecret' ||
          pair == 'privatekey' ||
          pair == 'secretkey' ||
          pair == 'sessionid' ||
          pair == 'authToken'.toLowerCase()) {
        return true;
      }
    }
    return false;
  }

  static const Set<String> _safeDeclarativeKeys = <String>{
    'referer',
    'usepost',
    'uselegacyparser',
    'adblocker',
    'adblockrules',
    'adblockfilters',
    'anticrawler',
    'anticrawlerenabled',
    'anticrawlerconfig',
    'anticrawlermode',
    'anticrawlertimeout',
    'identifier',
  };

  static const Set<String> _antiCrawlerDeclarativeKeys = <String>{
    'enabled',
    'captchatype',
    'captchaimage',
    'captchainput',
    'captchabutton',
    'captchadetecttype',
    'captchadetectvalue',
    'captchascript',
  };

  static bool isAntiCrawlerDeclarativeKey(String key) {
    final joined = _keyTokens(key).join();
    return _antiCrawlerDeclarativeKeys.contains(joined);
  }

  static bool isDangerousKey(String key) {
    final tokens = _keyTokens(key);
    final joined = tokens.join();
    if (_safeDeclarativeKeys.contains(joined) ||
        joined.startsWith('anticrawler')) {
      return false;
    }
    if (_dangerousKeyExact.contains(joined)) return true;
    return tokens.any(_dangerousKeyTokens.contains);
  }

  static bool containsSecretValue(String value, {bool headerContext = false}) {
    if (_privateKey.hasMatch(value) ||
        _jwt.hasMatch(value) ||
        _userInfoUrl.hasMatch(value) ||
        _sensitiveQuery.hasMatch(value)) {
      return true;
    }
    if (headerContext &&
        (_headerBearer.hasMatch(value) || _cookieLikeHeader.hasMatch(value))) {
      return true;
    }
    return false;
  }

  static bool containsDangerousValue(String value) =>
      _dangerousValue.hasMatch(value);

  static bool isForbiddenHeaderName(String name) {
    final lower = name.toLowerCase();
    return _forbiddenHeaders.contains(lower) || isSensitiveKey(name);
  }

  static void validateHeader(String name, String value) {
    if (!_headerName.hasMatch(name) || isForbiddenHeaderName(name)) {
      throw const StreamRuleFormatException('forbidden_header');
    }
    if (value.isEmpty ||
        value.length > 512 ||
        _controlOrBreak.hasMatch(value) ||
        containsSecretValue(value, headerContext: true) ||
        containsDangerousValue(value)) {
      throw const StreamRuleFormatException('invalid_header');
    }
  }
}

abstract final class StreamRuleUrlGuard {
  static const int maxUrlLength = 4096;

  static bool isSafeUri(Uri uri) {
    if (!<String>{'http', 'https'}.contains(uri.scheme)) return false;
    if (uri.host.isEmpty || uri.userInfo.isNotEmpty) return false;
    if (uri.host.contains('%')) return false;
    if (uri.hasPort && (uri.port <= 0 || uri.port > 65535)) return false;
    final host = uri.host.toLowerCase();
    if (host == 'localhost' ||
        host.endsWith('.localhost') ||
        host.endsWith('.local') ||
        host.endsWith('.internal')) {
      return false;
    }
    if (_isUnsafeIp(host)) return false;
    final raw = uri.toString();
    if (raw.length > maxUrlLength) return false;
    if (RegExp(r'[\x00-\x20\x7f\\<>"]').hasMatch(raw)) return false;
    return true;
  }

  static Uri resolveUrl(String raw, {Uri? baseUri}) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty ||
        trimmed.length > maxUrlLength ||
        RegExp(r'[\x00-\x20\x7f\\<>"]').hasMatch(trimmed)) {
      throw const StreamRuleFormatException('unsafe_url');
    }
    if (StreamRuleSafety.containsDangerousValue(trimmed) ||
        StreamRuleSafety.containsSecretValue(trimmed)) {
      throw const StreamRuleFormatException('unsafe_url');
    }
    final parsed = Uri.tryParse(trimmed);
    if (parsed == null) {
      throw const StreamRuleFormatException('unsafe_url');
    }
    final Uri? resolved;
    if (parsed.hasScheme) {
      resolved = parsed;
    } else if (baseUri != null) {
      if (!isSafeUri(baseUri)) {
        throw const StreamRuleFormatException('unsafe_url');
      }
      resolved = baseUri.resolveUri(parsed);
    } else {
      throw const StreamRuleFormatException('unsafe_url');
    }
    if (!isSafeUri(resolved)) {
      throw const StreamRuleFormatException('unsafe_url');
    }
    return resolved;
  }

  static Uri parseBaseUrl(String raw) => resolveUrl(raw);

  static bool _isUnsafeIp(String host) {
    if (host.startsWith('[') && host.endsWith(']')) {
      host = host.substring(1, host.length - 1);
    }
    if (RegExp(r'^\d{1,3}(?:\.\d{1,3}){3}$').hasMatch(host)) {
      final parts = host.split('.').map(int.parse).toList(growable: false);
      if (parts.any((part) => part > 255)) return true;
      final a = parts[0];
      final b = parts[1];
      if (a == 0 ||
          a == 10 ||
          a == 127 ||
          a >= 224 ||
          (a == 100 && b >= 64 && b <= 127) ||
          (a == 169 && b == 254) ||
          (a == 172 && b >= 16 && b <= 31) ||
          (a == 192 && b == 168)) {
        return true;
      }
      return false;
    }
    if (host.contains(':')) {
      final lower = host.toLowerCase();
      if (lower == '::1' ||
          lower == '::' ||
          lower.startsWith('fc') ||
          lower.startsWith('fd') ||
          lower.startsWith('fe8') ||
          lower.startsWith('fe9') ||
          lower.startsWith('fea') ||
          lower.startsWith('feb') ||
          lower.startsWith('::ffff:127.') ||
          lower.startsWith('::ffff:10.') ||
          lower.startsWith('::ffff:192.168.')) {
        return true;
      }
    }
    return false;
  }
}

sealed class StreamRuleFieldPlan {
  const StreamRuleFieldPlan(this.source);

  final String source;
}

final class StreamRuleXPathFieldPlan extends StreamRuleFieldPlan {
  StreamRuleXPathFieldPlan._(super.source, this._expression);

  final _XPathExpression _expression;
}

final class StreamRuleJsonFieldPlan extends StreamRuleFieldPlan {
  StreamRuleJsonFieldPlan._(super.source, this._path);

  final _JsonPath _path;
}

final class _SelectorSyntaxException implements Exception {
  const _SelectorSyntaxException();
}

enum _XPathAxis {
  child,
  descendant,
  descendantOrSelf,
  parent,
  ancestor,
  ancestorOrSelf,
  self,
  followingSibling,
  precedingSibling,
  attribute,
  following,
  preceding,
}

final class _XPathStep {
  const _XPathStep(this.axis, this.test, this.predicates);

  final _XPathAxis axis;
  final String test;
  final List<_XPathAst> predicates;
}

sealed class _XPathAst {
  const _XPathAst();
}

final class _XPathUnionAst extends _XPathAst {
  const _XPathUnionAst(this.branches);

  final List<_XPathAst> branches;
}

final class _XPathPathAst extends _XPathAst {
  const _XPathPathAst({
    required this.absolute,
    required this.descendantStart,
    required this.steps,
  });

  final bool absolute;
  final bool descendantStart;
  final List<_XPathStep> steps;
}

final class _XPathLiteralAst extends _XPathAst {
  const _XPathLiteralAst(this.value);

  final String value;
}

final class _XPathNumberAst extends _XPathAst {
  const _XPathNumberAst(this.value);

  final num value;
}

final class _XPathFunctionAst extends _XPathAst {
  const _XPathFunctionAst(this.name, this.args);

  final String name;
  final List<_XPathAst> args;
}

final class _XPathUnaryAst extends _XPathAst {
  const _XPathUnaryAst(this.operator, this.operand);

  final String operator;
  final _XPathAst operand;
}

final class _XPathBinaryAst extends _XPathAst {
  const _XPathBinaryAst(this.operator, this.left, this.right);

  final String operator;
  final _XPathAst left;
  final _XPathAst right;
}

enum _XPathTokenKind {
  eof,
  name,
  string,
  number,
  slash,
  doubleSlash,
  dot,
  dotDot,
  at,
  doubleColon,
  lParen,
  rParen,
  lBracket,
  rBracket,
  comma,
  pipe,
  plus,
  minus,
  operator,
}

final class _XPathToken {
  const _XPathToken(this.kind, this.text);

  final _XPathTokenKind kind;
  final String text;
}

final class _XPathEvalContext {
  const _XPathEvalContext({
    required this.document,
    required this.node,
    required this.position,
    required this.size,
  });

  final _DomNode document;
  final _DomNode node;
  final int position;
  final int size;
}

bool _isXPathWhitespace(int code) =>
    code == 0x20 || code == 0x09 || code == 0x0a || code == 0x0d;

bool _isXPathNameStart(int code) =>
    (code >= 0x41 && code <= 0x5a) ||
    (code >= 0x61 && code <= 0x7a) ||
    code == 0x5f;

bool _isXPathNamePart(int code) =>
    _isXPathNameStart(code) ||
    (code >= 0x30 && code <= 0x39) ||
    code == 0x2d ||
    code == 0x2e;

List<_XPathToken> _tokenizeXPath(String source) {
  final tokens = <_XPathToken>[];
  var index = 0;
  final length = source.length;
  while (index < length) {
    final code = source.codeUnitAt(index);
    if (_isXPathWhitespace(code)) {
      index++;
      continue;
    }
    if (code == 0x27 || code == 0x22) {
      final quote = code;
      index++;
      final start = index;
      while (index < length && source.codeUnitAt(index) != quote) {
        index++;
      }
      if (index >= length) throw const _SelectorSyntaxException();
      tokens.add(_XPathToken(_XPathTokenKind.string, source.substring(start, index)));
      index++;
      continue;
    }
    if (code >= 0x30 && code <= 0x39) {
      final start = index;
      index++;
      while (index < length) {
        final next = source.codeUnitAt(index);
        if (next == 0x2e) {
          index++;
          while (index < length) {
            final digit = source.codeUnitAt(index);
            if (digit < 0x30 || digit > 0x39) break;
            index++;
          }
          break;
        }
        if (next < 0x30 || next > 0x39) break;
        index++;
      }
      tokens.add(_XPathToken(_XPathTokenKind.number, source.substring(start, index)));
      continue;
    }
    if (code == 0x2f) {
      if (index + 1 < length && source.codeUnitAt(index + 1) == 0x2f) {
        tokens.add(const _XPathToken(_XPathTokenKind.doubleSlash, '//'));
        index += 2;
      } else {
        tokens.add(const _XPathToken(_XPathTokenKind.slash, '/'));
        index++;
      }
      continue;
    }
    if (code == 0x2e) {
      if (index + 1 < length && source.codeUnitAt(index + 1) == 0x2e) {
        tokens.add(const _XPathToken(_XPathTokenKind.dotDot, '..'));
        index += 2;
      } else {
        tokens.add(const _XPathToken(_XPathTokenKind.dot, '.'));
        index++;
      }
      continue;
    }
    if (code == 0x40) {
      tokens.add(const _XPathToken(_XPathTokenKind.at, '@'));
      index++;
      continue;
    }
    if (code == 0x3a && index + 1 < length && source.codeUnitAt(index + 1) == 0x3a) {
      tokens.add(const _XPathToken(_XPathTokenKind.doubleColon, '::'));
      index += 2;
      continue;
    }
    if (code == 0x28 || code == 0x29 || code == 0x5b || code == 0x5d ||
        code == 0x2c || code == 0x7c || code == 0x2b || code == 0x2d ||
        code == 0x2a) {
      final kind = switch (code) {
        0x28 => _XPathTokenKind.lParen,
        0x29 => _XPathTokenKind.rParen,
        0x5b => _XPathTokenKind.lBracket,
        0x5d => _XPathTokenKind.rBracket,
        0x2c => _XPathTokenKind.comma,
        0x7c => _XPathTokenKind.pipe,
        0x2b => _XPathTokenKind.plus,
        0x2d => _XPathTokenKind.minus,
        _ => _XPathTokenKind.name,
      };
      tokens.add(_XPathToken(kind, String.fromCharCode(code)));
      index++;
      continue;
    }
    if (code == 0x3d) {
      tokens.add(const _XPathToken(_XPathTokenKind.operator, '='));
      index++;
      continue;
    }
    if (code == 0x21) {
      if (index + 1 < length && source.codeUnitAt(index + 1) == 0x3d) {
        tokens.add(const _XPathToken(_XPathTokenKind.operator, '!='));
        index += 2;
        continue;
      }
      throw const _SelectorSyntaxException();
    }
    if (code == 0x3c || code == 0x3e) {
      final symbol = String.fromCharCode(code);
      if (index + 1 < length && source.codeUnitAt(index + 1) == 0x3d) {
        tokens.add(_XPathToken(_XPathTokenKind.operator, '$symbol='));
        index += 2;
      } else {
        tokens.add(_XPathToken(_XPathTokenKind.operator, symbol));
        index++;
      }
      continue;
    }
    if (_isXPathNameStart(code)) {
      final start = index;
      index++;
      while (index < length) {
        final next = source.codeUnitAt(index);
        if (_isXPathNamePart(next)) {
          index++;
          continue;
        }
        if (next == 0x3a &&
            !(index + 1 < length && source.codeUnitAt(index + 1) == 0x3a)) {
          index++;
          if (index >= length || !_isXPathNameStart(source.codeUnitAt(index))) {
            throw const _SelectorSyntaxException();
          }
          continue;
        }
        break;
      }
      tokens.add(_XPathToken(_XPathTokenKind.name, source.substring(start, index)));
      continue;
    }
    throw const _SelectorSyntaxException();
  }
  tokens.add(const _XPathToken(_XPathTokenKind.eof, ''));
  return tokens;
}

final class _XPathParser {
  _XPathParser(this.source) : _tokens = _tokenizeXPath(source);

  final String source;
  final List<_XPathToken> _tokens;
  int _index = 0;

  static const Set<String> _functions = <String>{
    'not',
    'starts-with',
    'contains',
    'normalize-space',
    'position',
    'last',
    'text',
    'node',
    'string',
    'string-length',
    'count',
    'true',
    'false',
    'name',
    'local-name',
  };

  _XPathToken get _current => _tokens[_index];
  _XPathToken _peek([int offset = 1]) =>
      _tokens[(_index + offset).clamp(0, _tokens.length - 1)];
  _XPathToken _advance() => _tokens[_index++];

  bool _isName(String lower) =>
      _current.kind == _XPathTokenKind.name &&
      _current.text.toLowerCase() == lower;

  _XPathAst parse() {
    final expression = _parseUnion();
    if (_current.kind != _XPathTokenKind.eof) {
      throw const _SelectorSyntaxException();
    }
    return expression;
  }

  _XPathAst _parseUnion() {
    var left = _parseOr();
    while (_current.kind == _XPathTokenKind.pipe) {
      _advance();
      final right = _parseOr();
      if (left is _XPathUnionAst) {
        left = _XPathUnionAst(<_XPathAst>[...left.branches, right]);
      } else {
        left = _XPathUnionAst(<_XPathAst>[left, right]);
      }
    }
    return left;
  }

  _XPathAst _parseOr() {
    var left = _parseAnd();
    while (_isName('or')) {
      _advance();
      left = _XPathBinaryAst('or', left, _parseAnd());
    }
    return left;
  }

  _XPathAst _parseAnd() {
    var left = _parseComparison();
    while (_isName('and')) {
      _advance();
      left = _XPathBinaryAst('and', left, _parseComparison());
    }
    return left;
  }

  _XPathAst _parseComparison() {
    var left = _parseAdditive();
    if (_current.kind == _XPathTokenKind.operator) {
      final operator = _advance().text;
      left = _XPathBinaryAst(operator, left, _parseAdditive());
    }
    return left;
  }

  _XPathAst _parseAdditive() {
    var left = _parseUnary();
    while (_current.kind == _XPathTokenKind.plus ||
        _current.kind == _XPathTokenKind.minus) {
      final operator = _advance().text;
      left = _XPathBinaryAst(operator, left, _parseUnary());
    }
    return left;
  }

  _XPathAst _parseUnary() {
    if (_current.kind == _XPathTokenKind.minus ||
        _current.kind == _XPathTokenKind.plus) {
      final operator = _advance().text;
      return _XPathUnaryAst(operator, _parseUnary());
    }
    return _parsePrimary();
  }

  _XPathAst _parsePrimary() {
    final token = _current;
    if (token.kind == _XPathTokenKind.string) {
      _advance();
      return _XPathLiteralAst(token.text);
    }
    if (token.kind == _XPathTokenKind.number) {
      _advance();
      final value = num.tryParse(token.text);
      if (value == null) throw const _SelectorSyntaxException();
      return _XPathNumberAst(value);
    }
    if (token.kind == _XPathTokenKind.lParen) {
      _advance();
      final inner = _parseUnion();
      if (_current.kind != _XPathTokenKind.rParen) {
        throw const _SelectorSyntaxException();
      }
      _advance();
      return inner;
    }
    if (token.kind == _XPathTokenKind.name &&
        _peek().kind == _XPathTokenKind.lParen) {
      return _parseFunctionCall();
    }
    if (_startsPath(token)) return _parsePath();
    throw const _SelectorSyntaxException();
  }

  bool _startsPath(_XPathToken token) =>
      token.kind == _XPathTokenKind.slash ||
      token.kind == _XPathTokenKind.doubleSlash ||
      token.kind == _XPathTokenKind.dot ||
      token.kind == _XPathTokenKind.dotDot ||
      token.kind == _XPathTokenKind.at ||
      token.kind == _XPathTokenKind.name ||
      (token.kind == _XPathTokenKind.name && token.text == '*');

  _XPathAst _parseFunctionCall() {
    final name = _advance().text.toLowerCase();
    if (!_functions.contains(name)) throw const _SelectorSyntaxException();
    _advance(); // (
    final args = <_XPathAst>[];
    if (_current.kind != _XPathTokenKind.rParen) {
      while (true) {
        args.add(_parseUnion());
        if (_current.kind == _XPathTokenKind.comma) {
          _advance();
          continue;
        }
        break;
      }
    }
    if (_current.kind != _XPathTokenKind.rParen) {
      throw const _SelectorSyntaxException();
    }
    _advance();
    return _XPathFunctionAst(name, List.unmodifiable(args));
  }

  _XPathAst _parsePath() {
    var absolute = false;
    var pendingDescendant = false;
    if (_current.kind == _XPathTokenKind.slash) {
      _advance();
      absolute = true;
    } else if (_current.kind == _XPathTokenKind.doubleSlash) {
      _advance();
      absolute = true;
      pendingDescendant = true;
    } else if (_current.kind == _XPathTokenKind.dot) {
      _advance();
      if (_current.kind == _XPathTokenKind.slash) {
        _advance();
      } else if (_current.kind == _XPathTokenKind.doubleSlash) {
        _advance();
        pendingDescendant = true;
      } else {
        return const _XPathPathAst(
          absolute: false,
          descendantStart: false,
          steps: <_XPathStep>[],
        );
      }
    }

    final steps = <_XPathStep>[];
    var descendantStart = pendingDescendant;
    while (true) {
      if (_current.kind == _XPathTokenKind.eof ||
          _current.kind == _XPathTokenKind.rBracket ||
          _current.kind == _XPathTokenKind.rParen ||
          _current.kind == _XPathTokenKind.comma ||
          _current.kind == _XPathTokenKind.pipe ||
          _current.kind == _XPathTokenKind.operator ||
          _current.kind == _XPathTokenKind.plus ||
          _current.kind == _XPathTokenKind.minus ||
          _isName('and') ||
          _isName('or')) {
        if (steps.isEmpty) throw const _SelectorSyntaxException();
        break;
      }
      _XPathAxis axis;
      String test;
      if (_current.kind == _XPathTokenKind.dot) {
        _advance();
        axis = _XPathAxis.self;
        test = 'node()';
      } else if (_current.kind == _XPathTokenKind.dotDot) {
        _advance();
        axis = _XPathAxis.parent;
        test = 'node()';
      } else if (_current.kind == _XPathTokenKind.at) {
        _advance();
        axis = _XPathAxis.attribute;
        test = _parseAttributeTest();
      } else if (_current.kind == _XPathTokenKind.name &&
          _peek().kind == _XPathTokenKind.doubleColon) {
        axis = _parseAxis(_advance().text);
        _advance(); // ::
        test = _parseStepTest();
      } else {
        axis = _XPathAxis.child;
        test = _parseStepTest();
      }
      if (pendingDescendant) {
        descendantStart = true;
        if (axis == _XPathAxis.child) axis = _XPathAxis.descendant;
        pendingDescendant = false;
      }
      final predicates = <_XPathAst>[];
      while (_current.kind == _XPathTokenKind.lBracket) {
        _advance();
        predicates.add(_parseUnion());
        if (_current.kind != _XPathTokenKind.rBracket) {
          throw const _SelectorSyntaxException();
        }
        _advance();
      }
      steps.add(_XPathStep(axis, test, List.unmodifiable(predicates)));
      if (_current.kind == _XPathTokenKind.slash) {
        _advance();
        continue;
      }
      if (_current.kind == _XPathTokenKind.doubleSlash) {
        _advance();
        pendingDescendant = true;
        continue;
      }
      break;
    }
    return _XPathPathAst(
      absolute: absolute,
      descendantStart: descendantStart,
      steps: List.unmodifiable(steps),
    );
  }

  String _parseAttributeTest() {
    if (_current.kind == _XPathTokenKind.name && _current.text == '*') {
      _advance();
      return '*';
    }
    if (_current.kind == _XPathTokenKind.name) {
      final name = _advance().text;
      if (!RegExp(r'^[A-Za-z_][A-Za-z0-9_.:-]*$').hasMatch(name)) {
        throw const _SelectorSyntaxException();
      }
      return name;
    }
    throw const _SelectorSyntaxException();
  }

  String _parseStepTest() {
    if (_current.kind == _XPathTokenKind.name && _current.text == '*') {
      _advance();
      return '*';
    }
    if (_current.kind == _XPathTokenKind.name) {
      if (_peek().kind == _XPathTokenKind.lParen) {
        final name = _advance().text.toLowerCase();
        if (name != 'text' && name != 'node') {
          throw const _SelectorSyntaxException();
        }
        _advance();
        if (_current.kind != _XPathTokenKind.rParen) {
          throw const _SelectorSyntaxException();
        }
        _advance();
        return '$name()';
      }
      final name = _advance().text;
      if (!RegExp(r'^[A-Za-z_][A-Za-z0-9_.:-]*$').hasMatch(name)) {
        throw const _SelectorSyntaxException();
      }
      return name;
    }
    throw const _SelectorSyntaxException();
  }

  _XPathAxis _parseAxis(String raw) {
    switch (raw.toLowerCase()) {
      case 'child':
        return _XPathAxis.child;
      case 'descendant':
        return _XPathAxis.descendant;
      case 'descendant-or-self':
        return _XPathAxis.descendantOrSelf;
      case 'parent':
        return _XPathAxis.parent;
      case 'ancestor':
        return _XPathAxis.ancestor;
      case 'ancestor-or-self':
        return _XPathAxis.ancestorOrSelf;
      case 'self':
        return _XPathAxis.self;
      case 'following-sibling':
        return _XPathAxis.followingSibling;
      case 'preceding-sibling':
        return _XPathAxis.precedingSibling;
      case 'attribute':
        return _XPathAxis.attribute;
      case 'following':
        return _XPathAxis.following;
      case 'preceding':
        return _XPathAxis.preceding;
      default:
        throw const _SelectorSyntaxException();
    }
  }
}

final class _XPathExpression {
  const _XPathExpression._(this.source, this._ast);

  final String source;
  final _XPathAst _ast;

  static _XPathExpression parse(String raw) {
    final source = raw.trim();
    if (source.isEmpty || source.length > 2048) {
      throw const _SelectorSyntaxException();
    }
    try {
      final ast = _XPathParser(source).parse();
      return _XPathExpression._(source, ast);
    } on _SelectorSyntaxException {
      rethrow;
    } catch (_) {
      throw const _SelectorSyntaxException();
    }
  }

  List<_DomNode> evaluate(_DomNode context, {_DomNode? document}) {
    final doc = document ?? context.root;
    final value = _evalXPathAst(
      _ast,
      _XPathEvalContext(document: doc, node: context, position: 1, size: 1),
    );
    if (value is List<_DomNode>) return value;
    if (value is _DomNode) return <_DomNode>[value];
    return const <_DomNode>[];
  }
}

Object? _evalXPathAst(_XPathAst ast, _XPathEvalContext context) {
  if (ast is _XPathLiteralAst) return ast.value;
  if (ast is _XPathNumberAst) return ast.value;
  if (ast is _XPathPathAst) return _evalXPathPath(ast, context);
  if (ast is _XPathUnionAst) {
    final result = <_DomNode>[];
    final seen = <_DomNode>{};
    for (final branch in ast.branches) {
      final value = _evalXPathAst(branch, context);
      final nodes = value is List<_DomNode>
          ? value
          : (value is _DomNode ? <_DomNode>[value] : const <_DomNode>[]);
      for (final node in nodes) {
        if (seen.add(node)) result.add(node);
      }
    }
    return result;
  }
  if (ast is _XPathUnaryAst) {
    final value = _xpathNumberValue(_evalXPathAst(ast.operand, context));
    return ast.operator == '-' ? -value : value;
  }
  if (ast is _XPathFunctionAst) return _evalXPathFunction(ast, context);
  if (ast is _XPathBinaryAst) {
    final operator = ast.operator;
    if (operator == 'and') {
      return _xpathBoolValue(_evalXPathAst(ast.left, context)) &&
          _xpathBoolValue(_evalXPathAst(ast.right, context));
    }
    if (operator == 'or') {
      return _xpathBoolValue(_evalXPathAst(ast.left, context)) ||
          _xpathBoolValue(_evalXPathAst(ast.right, context));
    }
    final left = _evalXPathAst(ast.left, context);
    final right = _evalXPathAst(ast.right, context);
    if (operator == '+' || operator == '-') {
      final a = _xpathNumberValue(left);
      final b = _xpathNumberValue(right);
      return operator == '+' ? a + b : a - b;
    }
    return _xpathCompare(operator, left, right);
  }
  return null;
}

List<_DomNode> _evalXPathPath(
  _XPathPathAst path,
  _XPathEvalContext context,
) {
  if (path.steps.isEmpty) return <_DomNode>[context.node];
  final relativeDoubleSlash =
      path.absolute && path.descendantStart && context.node.isElement;
  var current = <_DomNode>[
    path.absolute && !relativeDoubleSlash ? context.document : context.node,
  ];
  for (var stepIndex = 0; stepIndex < path.steps.length; stepIndex++) {
    final step = path.steps[stepIndex];
    final next = <_DomNode>[];
    for (final node in current) {
      var candidates = _xpathStepCandidates(
        node,
        step,
        includeSelf: stepIndex == 0 &&
            step.axis == _XPathAxis.descendant &&
            node.isDocument,
      );
      for (final predicate in step.predicates) {
        candidates = _applyXPathPredicate(candidates, predicate, context.document);
        if (candidates.isEmpty) break;
      }
      next.addAll(candidates);
    }
    current = next;
    if (current.isEmpty) break;
  }
  return current;
}

List<_DomNode> _xpathStepCandidates(
  _DomNode node,
  _XPathStep step, {
  required bool includeSelf,
}) {
  List<_DomNode> filter(Iterable<_DomNode> source) =>
      source.where((candidate) => _matchesXPathTest(candidate, step.test)).toList(growable: false);

  switch (step.axis) {
    case _XPathAxis.child:
      if (step.test == 'text()') {
        return node.children.where((child) => child.isText).toList(growable: false);
      }
      if (step.test == 'node()') {
        return List<_DomNode>.of(node.children, growable: false);
      }
      return filter(node.children);
    case _XPathAxis.descendant:
      if (step.test == 'text()') {
        return _domDescendants(node, includeSelf: false)
            .where((candidate) => candidate.isText)
            .toList(growable: false);
      }
      if (step.test == 'node()') {
        return _domDescendants(node, includeSelf: false);
      }
      return filter(_domDescendantElements(node, includeSelf: includeSelf));
    case _XPathAxis.descendantOrSelf:
      if (step.test == 'text()') {
        return _domDescendants(node, includeSelf: true)
            .where((candidate) => candidate.isText)
            .toList(growable: false);
      }
      if (step.test == 'node()') {
        return _domDescendants(node, includeSelf: true);
      }
      final elements = _domDescendantElements(node, includeSelf: true);
      return filter(elements);
    case _XPathAxis.parent:
      final parent = node.parent;
      if (parent == null) return const <_DomNode>[];
      return _matchesXPathTest(parent, step.test)
          ? <_DomNode>[parent]
          : const <_DomNode>[];
    case _XPathAxis.ancestor:
      final result = <_DomNode>[];
      var current = node.parent;
      while (current != null) {
        if (_matchesXPathTest(current, step.test)) result.add(current);
        current = current.parent;
      }
      return result;
    case _XPathAxis.ancestorOrSelf:
      final result = <_DomNode>[];
      _DomNode? current = node;
      while (current != null) {
        if (_matchesXPathTest(current, step.test)) result.add(current);
        current = current.parent;
      }
      return result;
    case _XPathAxis.self:
      return _matchesXPathTest(node, step.test)
          ? <_DomNode>[node]
          : const <_DomNode>[];
    case _XPathAxis.followingSibling:
    case _XPathAxis.precedingSibling:
      final parent = node.parent;
      if (parent == null) return const <_DomNode>[];
      final siblings = parent.children;
      final index = siblings.indexOf(node);
      if (index < 0) return const <_DomNode>[];
      final range = step.axis == _XPathAxis.followingSibling
          ? siblings.sublist(index + 1)
          : siblings.sublist(0, index);
      final ordered = step.axis == _XPathAxis.precedingSibling
          ? range.reversed
          : range;
      return filter(ordered);
    case _XPathAxis.attribute:
      if (!node.isElement) return const <_DomNode>[];
      if (step.test == '*') {
        return node.attributeNodes;
      }
      final attribute = node.attributeNode(step.test);
      return attribute == null ? const <_DomNode>[] : <_DomNode>[attribute];
    case _XPathAxis.following:
    case _XPathAxis.preceding:
      final all = _domDescendantElements(node.root, includeSelf: true);
      final start = all.indexOf(node);
      if (start < 0) return const <_DomNode>[];
      final following = all.where((candidate) {
        if (candidate == node) return false;
        if (!_isAfterInDocument(node, candidate)) return false;
        return node.followingOrPrecedingExcludesAncestor(candidate,
            following: true);
      });
      final preceding = all.where((candidate) {
        if (candidate == node) return false;
        if (!_isAfterInDocument(candidate, node)) return false;
        return candidate.followingOrPrecedingExcludesAncestor(node,
            following: false);
      });
      return filter(step.axis == _XPathAxis.following
          ? following
          : preceding.toList().reversed);
  }
}

bool _isAfterInDocument(_DomNode earlier, _DomNode later) {
  int indexOf(_DomNode node) {
    final all = <_DomNode>[];
    void visit(_DomNode current) {
      all.add(current);
      for (final child in current.children) {
        visit(child);
      }
    }
    visit(earlier.root);
    return all.indexOf(node);
  }
  return indexOf(earlier) < indexOf(later);
}

extension on _DomNode {
  bool followingOrPrecedingExcludesAncestor(_DomNode other,
      {required bool following}) {
    var current = following ? other.parent : parent;
    while (current != null) {
      if (current == this) return false;
      current = current.parent;
    }
    return true;
  }
}

List<_DomNode> _applyXPathPredicate(
  List<_DomNode> candidates,
  _XPathAst predicate,
  _DomNode document,
) {
  final result = <_DomNode>[];
  final size = candidates.length;
  for (var index = 0; index < size; index++) {
    final value = _evalXPathAst(
      predicate,
      _XPathEvalContext(
        document: document,
        node: candidates[index],
        position: index + 1,
        size: size,
      ),
    );
    if (_xpathPredicateMatches(value, index + 1)) {
      result.add(candidates[index]);
    }
  }
  return result;
}

bool _xpathPredicateMatches(Object? value, int position) {
  if (value is bool) return value;
  if (value is num) return value == position;
  if (value is String) return value.isNotEmpty;
  if (value is List<_DomNode>) return value.isNotEmpty;
  if (value is _DomNode) return true;
  return false;
}

Object? _evalXPathFunction(_XPathFunctionAst function, _XPathEvalContext context) {
  Object? arg(int index) =>
      index < function.args.length ? _evalXPathAst(function.args[index], context) : null;
  String text(int index) => _xpathStringValue(arg(index));
  switch (function.name) {
    case 'position':
      return context.position;
    case 'last':
      return context.size;
    case 'not':
      return !_xpathBoolValue(arg(0));
    case 'starts-with':
      return text(0).startsWith(text(1));
    case 'contains':
      return text(0).contains(text(1));
    case 'normalize-space':
      final source = function.args.isEmpty
          ? context.node.rawValue
          : _xpathStringValue(arg(0));
      return _normalizeXPathSpace(source);
    case 'text':
      return context.node.children
          .where((child) => child.isText)
          .toList(growable: false);
    case 'node':
      return <_DomNode>[context.node];
    case 'string':
      return function.args.isEmpty
          ? context.node.rawValue
          : _xpathStringValue(arg(0));
    case 'string-length':
      return text(0).length;
    case 'count':
      final value = arg(0);
      return value is List<_DomNode> ? value.length : 0;
    case 'true':
      return true;
    case 'false':
      return false;
    case 'name':
    case 'local-name':
      final value = arg(0);
      _DomNode? node;
      if (value is List<_DomNode> && value.isNotEmpty) {
        node = value.first;
      } else if (value is _DomNode) {
        node = value;
      } else if (function.args.isEmpty) {
        node = context.node;
      }
      if (node == null) return '';
      if (node.isAttribute) return node.name;
      return node.name;
    default:
      throw const _SelectorSyntaxException();
  }
}

String _normalizeXPathSpace(String input) => input
    .replaceAll('\u00A0', ' ')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

String _xpathStringValue(Object? value) {
  if (value is String) return value;
  if (value is num) {
    if (value is int) return value.toString();
    if (value.isFinite && value == value.roundToDouble()) {
      return value.toInt().toString();
    }
    return value.toString();
  }
  if (value is bool) return value ? 'true' : 'false';
  if (value is _DomNode) return value.rawValue;
  if (value is List<_DomNode>) {
    return value.isEmpty ? '' : value.first.rawValue;
  }
  return '';
}

bool _xpathBoolValue(Object? value) {
  if (value is bool) return value;
  if (value is num) return value != 0;
  if (value is String) return value.isNotEmpty;
  if (value is _DomNode) return true;
  if (value is List<_DomNode>) return value.isNotEmpty;
  return false;
}

num _xpathNumberValue(Object? value) {
  if (value is num) return value;
  return num.tryParse(_xpathStringValue(value).trim()) ?? double.nan;
}

bool _xpathCompare(String operator, Object? left, Object? right) {
  if (left is List<_DomNode> || right is List<_DomNode>) {
    final leftNodes = left is List<_DomNode>
        ? left
        : (left is _DomNode ? <_DomNode>[left] : null);
    final rightNodes = right is List<_DomNode>
        ? right
        : (right is _DomNode ? <_DomNode>[right] : null);
    if (leftNodes != null && rightNodes != null) {
      for (final a in leftNodes) {
        for (final b in rightNodes) {
          if (_compareScalar(operator, a.rawValue, b.rawValue)) return true;
        }
      }
      return false;
    }
    if (leftNodes != null) {
      return leftNodes.any((node) => _compareScalar(operator, node.rawValue, right));
    }
    return rightNodes!
        .any((node) => _compareScalar(operator, left, node.rawValue));
  }
  return _compareScalar(operator, left, right);
}

bool _compareScalar(String operator, Object? left, Object? right) {
  num? leftNum;
  num? rightNum;
  if (left is num) leftNum = left;
  if (right is num) rightNum = right;
  if (leftNum != null || rightNum != null) {
    leftNum ??= num.tryParse(_xpathStringValue(left).trim());
    rightNum ??= num.tryParse(_xpathStringValue(right).trim());
    if (leftNum != null && rightNum != null) {
      return _compareNumbers(operator, leftNum, rightNum);
    }
  }
  if (operator == '<' ||
      operator == '<=' ||
      operator == '>' ||
      operator == '>=') {
    final a = num.tryParse(_xpathStringValue(left).trim());
    final b = num.tryParse(_xpathStringValue(right).trim());
    if (a != null && b != null) return _compareNumbers(operator, a, b);
  }
  final a = _xpathStringValue(left);
  final b = _xpathStringValue(right);
  return switch (operator) {
    '=' => a == b,
    '!=' => a != b,
    '<' => a.compareTo(b) < 0,
    '<=' => a.compareTo(b) <= 0,
    '>' => a.compareTo(b) > 0,
    '>=' => a.compareTo(b) >= 0,
    _ => false,
  };
}

bool _compareNumbers(String operator, num left, num right) => switch (operator) {
      '=' => left == right,
      '!=' => left != right,
      '<' => left < right,
      '<=' => left <= right,
      '>' => left > right,
      '>=' => left >= right,
      _ => false,
    };

final class _JsonSegment {
  const _JsonSegment.key(this.key)
      : index = null,
        wildcard = false;

  const _JsonSegment.index(this.index)
      : key = null,
        wildcard = false;

  const _JsonSegment.wildcard()
      : key = null,
        index = null,
        wildcard = true;

  final String? key;
  final int? index;
  final bool wildcard;
}

final class _JsonPath {
  const _JsonPath(this.source, this.absolute, this.segments);

  final String source;
  final bool absolute;
  final List<_JsonSegment> segments;

  static _JsonPath parse(String raw) {
    final source = raw.trim();
    if (source.isEmpty || source.length > 512) {
      throw const _SelectorSyntaxException();
    }
    var index = 0;
    var absolute = false;
    if (source.startsWith(r'$')) {
      absolute = true;
      index = 1;
    }
    final segments = <_JsonSegment>[];
    while (index < source.length) {
      if (source[index] == '.') {
        index += 1;
        if (index >= source.length) throw const _SelectorSyntaxException();
      }
      if (source[index] == '[') {
        final close = source.indexOf(']', index + 1);
        if (close < 0) throw const _SelectorSyntaxException();
        final content = source.substring(index + 1, close).trim();
        if (content.isEmpty || content == '*') {
          segments.add(const _JsonSegment.wildcard());
        } else if (int.tryParse(content) != null) {
          final parsed = int.parse(content);
          if (parsed < 0) throw const _SelectorSyntaxException();
          segments.add(_JsonSegment.index(parsed));
        } else if (content.length >= 2 &&
            ((content.startsWith("'") && content.endsWith("'")) ||
                (content.startsWith('"') && content.endsWith('"')))) {
          final key = content.substring(1, content.length - 1);
          if (key.isEmpty) throw const _SelectorSyntaxException();
          segments.add(_JsonSegment.key(key));
        } else if (RegExp(r'^[A-Za-z0-9_$-]+$').hasMatch(content)) {
          segments.add(_JsonSegment.key(content));
        } else {
          throw const _SelectorSyntaxException();
        }
        index = close + 1;
        if (index < source.length && source[index] != '.' && source[index] != '[') {
          throw const _SelectorSyntaxException();
        }
        continue;
      }
      final start = index;
      while (index < source.length &&
          source[index] != '.' &&
          source[index] != '[') {
        index += 1;
      }
      final key = source.substring(start, index);
      if (!RegExp(r'^[A-Za-z0-9_$-]+$').hasMatch(key)) {
        throw const _SelectorSyntaxException();
      }
      segments.add(_JsonSegment.key(key));
      if (index < source.length && source[index] == '.') {
        index += 1;
        if (index >= source.length) throw const _SelectorSyntaxException();
      } else if (index < source.length && source[index] == '[') {
        // Loop handles the bracket segment.
      } else if (index < source.length) {
        throw const _SelectorSyntaxException();
      }
    }
    if (segments.isEmpty) throw const _SelectorSyntaxException();
    return _JsonPath(source, absolute, List.unmodifiable(segments));
  }

  List<Object?> evaluate(Object? root, Object? context) {
    var current = <Object?>[
      context ?? root,
    ];
    for (final segment in segments) {
      final next = <Object?>[];
      for (final value in current) {
        if (segment.wildcard) {
          if (value is List) {
            next.addAll(value);
          } else if (value is Map) {
            next.addAll(value.values);
          }
        } else if (segment.index != null) {
          if (value is List && segment.index! < value.length) {
            next.add(value[segment.index!]);
          }
        } else if (segment.key != null) {
          if (value is Map && value.containsKey(segment.key)) {
            next.add(value[segment.key]);
          }
        }
      }
      current = next;
      if (current.isEmpty) break;
    }
    return current;
  }
}

const StreamRuleCompiler streamRuleCompiler = StreamRuleCompiler();

final class StreamRuleCompiler {
  const StreamRuleCompiler();

  StreamRuleCompileResult compile(StreamRuleDocument document) {
    final state = _CompileState(document);
    final result = state.compile();
    return result;
  }
}

final class _CompileState {
  _CompileState(this.document);

  final StreamRuleDocument document;
  final List<StreamRuleDiagnostic> diagnostics = <StreamRuleDiagnostic>[];

  Map<String, Object?> get payload => document.payload;

  StreamRuleCompileResult compile() {
    final baseUri = _parseBaseUri();
    final commonHeaders = _commonHeaders();
    final stages = <StreamRuleStageKind, CompiledStreamRuleStage>{};
    if (commonHeaders != null) {
      if (_isFlatK1()) {
        final search = _compileK1Search(baseUri, commonHeaders);
        if (search != null) stages[StreamRuleStageKind.search] = search;
        final chapter = _compileK1Chapter(baseUri, commonHeaders);
        if (chapter != null) stages[StreamRuleStageKind.chapter] = chapter;
        final play = _compileK1EpisodePage(baseUri, commonHeaders);
        if (play != null) stages[StreamRuleStageKind.play] = play;
      } else {
        final detailRaw = _stageMap('detail');
        for (final kind in StreamRuleStageKind.values) {
          Map<String, Object?>? raw;
          if (kind == StreamRuleStageKind.chapter) {
            raw = _stageMap('chapter') ??
                _stageMap('chapters') ??
                (detailRaw?['chapter'] is Map
                    ? _castMap(detailRaw!['chapter'])
                    : null) ??
                (detailRaw?['chapters'] is Map
                    ? _castMap(detailRaw!['chapters'])
                    : null);
          } else if (kind == StreamRuleStageKind.play) {
            raw = _stageMap('play') ??
                (detailRaw?['play'] is Map
                    ? _castMap(detailRaw!['play'])
                    : null);
          } else {
            raw = _stageMap(kind.key);
          }
          if (raw == null) {
            if (kind == StreamRuleStageKind.search) {
              _error('missing_stage', '缺少搜索阶段声明');
            }
            continue;
          }
          final stage = _compileStage(kind, raw, baseUri, commonHeaders);
          if (stage != null) stages[kind] = stage;
        }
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
      stages: Map.unmodifiable(stages),
      baseUri: baseUri,
      diagnostics: List.unmodifiable(diagnostics),
    );
    return StreamRuleCompileResult(
      compiled: compiled,
      diagnostics: List.unmodifiable(diagnostics),
    );
  }

  Uri? _parseBaseUri() {
    final raw = _firstString(<Map<String, Object?>?>[
      payload,
      payload,
    ], const <String>['baseUrl', 'baseURL', 'base_url']);
    if (raw == null) return null;
    try {
      return StreamRuleUrlGuard.parseBaseUrl(raw);
    } on StreamRuleFormatException {
      _error('invalid_base_url', '规则基础地址无效');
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

  Map<String, String>? _commonHeaders() {
    final headers = <String, String>{};
    bool add(String name, String key) {
      final raw = payload[key];
      if (raw == null) return true;
      if (raw is! String) {
        _error('invalid_field', '$key 字段类型无效');
        return false;
      }
      final value = raw.trim();
      if (value.isEmpty) return true;
      try {
        StreamRuleSafety.validateHeader(name, value);
      } on StreamRuleFormatException {
        _error('invalid_header', '$key 字段不安全');
        return false;
      }
      headers[name] = value;
      return true;
    }

    if (!add('User-Agent', 'userAgent')) return null;
    if (!add('Referer', 'referer')) return null;
    return headers;
  }

  CompiledStreamRuleStage? _compileK1Search(
    Uri? baseUri,
    Map<String, String> headers,
  ) {
    final before = diagnostics.length;
    final mode =
        (_firstString(<Map<String, Object?>?>[payload], const <String>['searchMode']) ??
                'xpath')
            .toLowerCase();
    if (mode == 'xpath') {
      final url = _firstString(
        <Map<String, Object?>?>[payload],
        const <String>['searchURL'],
      );
      if (url == null) {
        _error('missing_request_url', '搜索地址缺失');
        return null;
      }
      if (!_validateUrlTemplate(url, baseUri)) return null;
      final listRaw = _firstString(
        <Map<String, Object?>?>[payload],
        const <String>['searchList'],
      );
      final nameRaw = _firstString(
        <Map<String, Object?>?>[payload],
        const <String>['searchName'],
      );
      final resultRaw = _firstString(
        <Map<String, Object?>?>[payload],
        const <String>['searchResult'],
      );
      if (listRaw == null || nameRaw == null || resultRaw == null) {
        _error('missing_selector', '搜索选择器缺少字段');
        return null;
      }
      final listPlan =
          _compileSelector(listRaw, StreamRuleResponseFormat.xpath);
      final namePlan =
          _compileSelector(nameRaw, StreamRuleResponseFormat.xpath);
      final urlPlan =
          _compileSelector(resultRaw, StreamRuleResponseFormat.xpath);
      if (listPlan == null || namePlan == null || urlPlan == null) return null;
      if (diagnostics.length != before) return null;
      final rawUsePost = payload['usePost'];
      if (rawUsePost != null && rawUsePost is! bool) {
        _error('invalid_field', 'usePost 字段类型无效');
        return null;
      }
      final method = rawUsePost == true ? 'POST' : 'GET';
      return CompiledStreamRuleStage(
        kind: StreamRuleStageKind.search,
        requestFormat: StreamRuleRequestFormat.xpath,
        responseFormat: StreamRuleResponseFormat.xpath,
        urlTemplate: url,
        method: method,
        headers: Map.unmodifiable(headers),
        bodyTemplate: null,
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
      _error('unsupported_search_mode', '不支持的搜索模式');
      return null;
    }
    final configRaw = payload['searchApiConfig'];
    if (configRaw is! Map) {
      _error('missing_field', '搜索 API 配置缺失');
      return null;
    }
    final config = _castMap(configRaw);
    final requestRaw = config['request'];
    if (requestRaw is! Map) {
      _error('missing_field', '搜索 API 请求配置缺失');
      return null;
    }
    final request = _castMap(requestRaw);
    final url = _firstString(
      <Map<String, Object?>?>[request],
      const <String>['url'],
    );
    if (url == null) {
      _error('missing_request_url', '搜索 API 地址缺失');
      return null;
    }
    if (!_validateUrlTemplate(url, baseUri)) return null;
    final method =
        (_firstString(<Map<String, Object?>?>[request], const <String>['method']) ??
                'GET')
            .toUpperCase();
    if (method != 'GET' && method != 'POST') {
      _error('unsupported_request_method', '仅支持 GET 与 POST 请求');
      return null;
    }
    final query = request['query'] is Map
        ? _castMap(request['query'])
        : const <String, Object?>{};
    if (request.containsKey('query') && request['query'] is! Map) {
      _error('invalid_field', '查询参数必须为对象');
      return null;
    }
    if (!_validateQueryTemplate(query)) return null;
    final bodyTypeRaw =
        _firstString(<Map<String, Object?>?>[request], const <String>['bodyType']);
    final formBody = _parseFormBodyType(bodyTypeRaw);
    if (formBody == null) return null;
    final body = request.containsKey('body')
        ? request['body']
        : request['data'];
    if (body != null && method != 'POST') {
      _error('body_requires_post', '请求体仅支持 POST');
      return null;
    }
    if (body != null && !_validateBodyTemplate(body)) return null;

    final listRaw = _firstString(
      <Map<String, Object?>?>[config],
      const <String>['listPath'],
    );
    final nameRaw = _firstString(
      <Map<String, Object?>?>[config],
      const <String>['namePath'],
    );
    final sourceRaw = _firstString(
      <Map<String, Object?>?>[config],
      const <String>['sourcePath'],
    );
    if (listRaw == null || nameRaw == null || sourceRaw == null) {
      _error('missing_selector', '搜索 API 字段路径缺失');
      return null;
    }
    String? itemUrlTemplate;
    final rawSourceTemplate = config['sourceTemplate'];
    if (rawSourceTemplate != null) {
      if (rawSourceTemplate is! String) {
        _error('invalid_field', 'sourceTemplate 类型无效');
        return null;
      }
      final trimmed = rawSourceTemplate.trim();
      if (trimmed.isNotEmpty) {
        if (!_validateUrlTemplate(trimmed, baseUri)) return null;
        itemUrlTemplate = trimmed;
      }
    }
    final listPlan = _compileSelector(listRaw, StreamRuleResponseFormat.api);
    final namePlan = _compileSelector(nameRaw, StreamRuleResponseFormat.api);
    final sourcePlan =
        _compileSelector(sourceRaw, StreamRuleResponseFormat.api);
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

  CompiledStreamRuleStage? _compileK1Chapter(
    Uri? baseUri,
    Map<String, String> headers,
  ) {
    final before = diagnostics.length;
    final mode =
        (_firstString(<Map<String, Object?>?>[payload], const <String>['chapterMode']) ??
                'xpath')
            .toLowerCase();
    if (mode == 'xpath') {
      final urlTemplate = _firstString(
            <Map<String, Object?>?>[payload],
            const <String>['chapterURL', 'chapterUrl'],
          ) ??
          '@url';
      if (!_validateUrlTemplate(urlTemplate, baseUri)) return null;
      final roadsRaw = _firstString(
        <Map<String, Object?>?>[payload],
        const <String>['chapterRoads'],
      );
      final resultRaw = _firstString(
        <Map<String, Object?>?>[payload],
        const <String>['chapterResult'],
      );
      if (roadsRaw == null || resultRaw == null) {
        _error('missing_selector', '章节选择器缺少字段');
        return null;
      }
      final roadsPlan =
          _compileSelector(roadsRaw, StreamRuleResponseFormat.xpath);
      final resultPlan =
          _compileSelector(resultRaw, StreamRuleResponseFormat.xpath);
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
      _error('unsupported_chapter_mode', '不支持的章节模式');
      return null;
    }
    final configRaw = payload['chapterApiConfig'];
    if (configRaw is! Map) {
      _error('missing_field', '章节 API 配置缺失');
      return null;
    }
    final config = _castMap(configRaw);
    final requestRaw = config['request'];
    if (requestRaw is! Map) {
      _error('missing_field', '章节 API 请求配置缺失');
      return null;
    }
    final request = _castMap(requestRaw);
    final url = _firstString(
      <Map<String, Object?>?>[request],
      const <String>['url'],
    );
    if (url == null) {
      _error('missing_request_url', '章节 API 地址缺失');
      return null;
    }
    if (!_validateUrlTemplate(url, baseUri)) return null;
    final method =
        (_firstString(<Map<String, Object?>?>[request], const <String>['method']) ??
                'GET')
            .toUpperCase();
    if (method != 'GET' && method != 'POST') {
      _error('unsupported_request_method', '仅支持 GET 与 POST 请求');
      return null;
    }
    final query = request['query'] is Map
        ? _castMap(request['query'])
        : const <String, Object?>{};
    if (request.containsKey('query') && request['query'] is! Map) {
      _error('invalid_field', '查询参数必须为对象');
      return null;
    }
    if (!_validateQueryTemplate(query)) return null;
    final bodyTypeRaw =
        _firstString(<Map<String, Object?>?>[request], const <String>['bodyType']);
    final formBody = _parseFormBodyType(bodyTypeRaw);
    if (formBody == null) return null;
    final body = request.containsKey('body') ? request['body'] : request['data'];
    if (body != null && method != 'POST') {
      _error('body_requires_post', '请求体仅支持 POST');
      return null;
    }
    if (body != null && !_validateBodyTemplate(body)) return null;

    final format =
        (_firstString(<Map<String, Object?>?>[config], const <String>['format']) ??
                'nested')
            .toLowerCase();
    if (format == 'nested') {
      final roadsRaw = _firstString(
        <Map<String, Object?>?>[config],
        const <String>['roadsPath'],
      );
      final roadNameRaw = _firstString(
        <Map<String, Object?>?>[config],
        const <String>['roadNamePath'],
      );
      final episodesRaw = _firstString(
        <Map<String, Object?>?>[config],
        const <String>['episodesPath'],
      );
      final episodeNameRaw = _firstString(
        <Map<String, Object?>?>[config],
        const <String>['episodeNamePath'],
      );
      final episodeUrlRaw = _firstString(
        <Map<String, Object?>?>[config],
        const <String>['episodeUrlPath'],
      );
      if (episodesRaw == null ||
          episodeNameRaw == null ||
          episodeUrlRaw == null) {
        _error('missing_selector', '章节 API 字段路径缺失');
        return null;
      }
      final flatEpisodes = roadsRaw == null && roadNameRaw == null;
      if (!flatEpisodes && (roadsRaw == null || roadNameRaw == null)) {
        _error('missing_selector', '章节 API 字段路径缺失');
        return null;
      }
      final roadsPlan = roadsRaw == null
          ? null
          : _compileSelector(roadsRaw, StreamRuleResponseFormat.api);
      final roadNamePlan = roadNameRaw == null
          ? null
          : _compileSelector(roadNameRaw, StreamRuleResponseFormat.api);
      final episodesPlan =
          _compileSelector(episodesRaw, StreamRuleResponseFormat.api);
      final episodeNamePlan =
          _compileSelector(episodeNameRaw, StreamRuleResponseFormat.api);
      final episodeUrlPlan =
          _compileSelector(episodeUrlRaw, StreamRuleResponseFormat.api);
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
      final roadNamesRaw = _firstString(
        <Map<String, Object?>?>[config],
        const <String>['roadNamesPath'],
      );
      final roadEpisodesRaw = _firstString(
        <Map<String, Object?>?>[config],
        const <String>['roadEpisodesPath'],
      );
      final roadSeparator = _firstString(
        <Map<String, Object?>?>[config],
        const <String>['roadSeparator'],
      );
      final episodeSeparator = _firstString(
        <Map<String, Object?>?>[config],
        const <String>['episodeSeparator'],
      );
      final fieldSeparator = _firstString(
        <Map<String, Object?>?>[config],
        const <String>['fieldSeparator'],
      );
      if (roadNamesRaw == null ||
          roadEpisodesRaw == null ||
          roadSeparator == null ||
          episodeSeparator == null ||
          fieldSeparator == null) {
        _error('missing_selector', '章节分隔配置缺失');
        return null;
      }
      if (roadSeparator.length > 16 ||
          episodeSeparator.length > 16 ||
          fieldSeparator.length > 16) {
        _error('invalid_field', '章节分隔符过长');
        return null;
      }
      final roadNamesPlan =
          _compileSelector(roadNamesRaw, StreamRuleResponseFormat.api);
      final roadEpisodesPlan =
          _compileSelector(roadEpisodesRaw, StreamRuleResponseFormat.api);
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
    _error('unsupported_chapter_format', '不支持的章节响应格式');
    return null;
  }

  CompiledStreamRuleStage? _compileK1EpisodePage(
    Uri? baseUri,
    Map<String, String> headers,
  ) {
    final configRaw = payload['chapterApiConfig'];
    if (configRaw is! Map) return null;
    final config = _castMap(configRaw);
    final episodePageRaw = config['episodePage'];
    if (episodePageRaw == null) return null;
    if (episodePageRaw is! Map) {
      _error('invalid_field', '播放页配置必须为对象');
      return null;
    }
    final episodePage = _castMap(episodePageRaw);
    final url = _firstString(
      <Map<String, Object?>?>[episodePage],
      const <String>['url'],
    );
    if (url == null) {
      _error('missing_request_url', '播放页地址缺失');
      return null;
    }
    if (!_validateUrlTemplate(url, baseUri)) return null;
    final method =
        (_firstString(<Map<String, Object?>?>[episodePage], const <String>['method']) ??
                'GET')
            .toUpperCase();
    if (method != 'GET' && method != 'POST') {
      _error('unsupported_request_method', '仅支持 GET 与 POST 请求');
      return null;
    }
    final query = episodePage['query'] is Map
        ? _castMap(episodePage['query'])
        : const <String, Object?>{};
    if (episodePage.containsKey('query') && episodePage['query'] is! Map) {
      _error('invalid_field', '查询参数必须为对象');
      return null;
    }
    if (!_validateQueryTemplate(query)) return null;
    final bodyTypeRaw =
        _firstString(<Map<String, Object?>?>[episodePage], const <String>['bodyType']);
    final formBody = _parseFormBodyType(bodyTypeRaw);
    if (formBody == null) return null;
    final body = episodePage.containsKey('body')
        ? episodePage['body']
        : episodePage['data'];
    if (body != null && method != 'POST') {
      _error('body_requires_post', '请求体仅支持 POST');
      return null;
    }
    if (body != null && !_validateBodyTemplate(body)) return null;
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
      _error('too_many_query_parameters', '查询参数数量超限');
      return false;
    }
    for (final entry in query.entries) {
      final key = entry.key;
      if (!RegExp(r'^[A-Za-z0-9_.-]{1,64}$').hasMatch(key) ||
          _templatePattern.hasMatch(key)) {
        _error('invalid_field', '查询参数名称无效');
        return false;
      }
      final value = entry.value;
      if (value is! String && value is! num && value is! bool) {
        _error('invalid_field', '查询参数值类型无效');
        return false;
      }
      if (value is String &&
          (StreamRuleSafety.containsSecretValue(value) ||
              StreamRuleSafety.containsDangerousValue(value))) {
        _error('dangerous_value', '查询参数包含受限内容');
        return false;
      }
    }
    return true;
  }

  Map<String, Object?>? _stageMap(String key) {
    final value = payload[key];
    if (value == null) return null;
    if (value is! Map) {
      _error('invalid_field', '阶段声明必须为对象');
      return null;
    }
    return _castMap(value);
  }

  CompiledStreamRuleStage? _compileStage(
    StreamRuleStageKind kind,
    Map<String, Object?> stageRaw,
    Uri? baseUri,
    Map<String, String> commonHeaders,
  ) {
    final before = diagnostics.length;
    final requestMap = stageRaw['request'] is Map
        ? _castMap(stageRaw['request'])
        : const <String, Object?>{};
    final responseMap = stageRaw['response'] is Map
        ? _castMap(stageRaw['response'])
        : const <String, Object?>{};
    final fieldsMap = responseMap['fields'] is Map
        ? _castMap(responseMap['fields'])
        : (stageRaw['fields'] is Map
            ? _castMap(stageRaw['fields'])
            : const <String, Object?>{});

    final rawUrl = _firstString(<Map<String, Object?>?>[
      requestMap,
      stageRaw,
    ], const <String>['url', 'requestUrl', 'endpoint', 'api', 'path']);
    if (rawUrl == null || rawUrl.trim().isEmpty) {
      _error('missing_request_url', '阶段缺少请求地址');
      return null;
    }
    final urlTemplate = rawUrl.trim();
    if (!_validateUrlTemplate(urlTemplate, baseUri)) return null;

    final rawMethod = _firstString(<Map<String, Object?>?>[
      requestMap,
      stageRaw,
    ], const <String>['method']);
    final method = (rawMethod ?? 'GET').trim().toUpperCase();
    if (method != 'GET' && method != 'POST') {
      _error('unsupported_request_method', '仅支持 GET 与 POST 请求');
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

    final requestFormatRaw = _firstString(<Map<String, Object?>?>[
      stageRaw,
      requestMap,
    ], const <String>['requestType', 'requestFormat']);
    final rootRequestFormat = _firstString(<Map<String, Object?>?>[
      payload,
    ], const <String>['requestType', 'requestFormat']);
    final requestFormat = _parseRequestFormat(
      requestFormatRaw ?? rootRequestFormat ?? (method == 'POST' || rawBody != null ? 'api' : 'xpath'),
    );
    if (requestFormat == null) return null;

    final responseFormatRaw = _firstString(<Map<String, Object?>?>[
      responseMap,
      stageRaw,
    ], const <String>['responseType', 'format', 'type']);
    final rootResponseFormat = _firstString(<Map<String, Object?>?>[
      payload,
    ], const <String>['responseType', 'format']);
    final responseFormat = _parseResponseFormat(
      responseFormatRaw ?? rootResponseFormat,
    );
    if (responseFormat == null) return null;

    final rawBodyType = _firstString(<Map<String, Object?>?>[
      requestMap,
      stageRaw,
    ], const <String>['bodyType', 'bodyFormat']);
    var formBody = _parseFormBodyType(rawBodyType);
    if (formBody == null) return null;

    if (requestFormat == StreamRuleRequestFormat.xpath) {
      if (rawBody != null) {
        if (rawBody is! String && rawBody is! Map) {
          _error('invalid_field', 'XPath POST 请求体必须为表单或字符串');
          return null;
        }
        formBody = true;
      }
    }
    if (rawBody != null && method != 'POST') {
      _error('body_requires_post', '请求体仅支持 POST');
      return null;
    }
    if (rawBody != null && !_validateBodyTemplate(rawBody)) return null;

    final headers = <String, String>{...commonHeaders};
    final rawHeaders = requestMap['headers'] ?? stageRaw['headers'];
    if (rawHeaders != null) {
      if (rawHeaders is! Map) {
        _error('invalid_field', '请求头必须为对象');
        return null;
      }
      final map = _castMap(rawHeaders);
      if (map.length > 24) {
        _error('too_many_headers', '请求头数量超限');
        return null;
      }
      for (final entry in map.entries) {
        if (entry.value is! String) {
          _error('invalid_header', '请求头名称和值必须为字符串');
          return null;
        }
        final name = entry.key;
        final value = entry.value as String;
        if (StreamRuleSafety.isSensitiveKey(name) ||
            StreamRuleSafety.containsSecretValue(value, headerContext: true)) {
          _error('secret_field', '规则包含敏感请求头，已拒绝导入');
          return null;
        }
        if (StreamRuleSafety.isDangerousKey(name) ||
            StreamRuleSafety.containsDangerousValue(value)) {
          _error('dangerous_field', '规则包含危险字段，已拒绝导入');
          return null;
        }
        try {
          StreamRuleSafety.validateHeader(name, value);
        } on StreamRuleFormatException catch (error) {
          _error(error.code, '请求头不安全');
          return null;
        }
        final lower = name.toLowerCase();
        headers.removeWhere((key, _) => key.toLowerCase() == lower);
        headers[name] = value;
      }
    }

    final listSelector = _firstString(<Map<String, Object?>?>[
      responseMap,
      stageRaw,
    ], const <String>['list', 'items', 'results', 'chapterList']);
    if (listSelector == null &&
        (kind == StreamRuleStageKind.search ||
            kind == StreamRuleStageKind.chapter ||
            kind == StreamRuleStageKind.play)) {
      _error('missing_selector', '阶段缺少列表选择器');
      return null;
    }

    StreamRuleFieldPlan? listPlan;
    if (listSelector != null) {
      listPlan = _compileSelector(listSelector, responseFormat);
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
          ? _firstString(<Map<String, Object?>?>[
                fieldsMap,
                responseMap,
              ], entry.value) ??
              _firstString(<Map<String, Object?>?>[
                stageRaw,
              ], const <String>[
                'result',
                'href',
                'link',
                'playUrl',
                'src',
                'route',
              ])
          : _firstString(<Map<String, Object?>?>[
              fieldsMap,
              responseMap,
              stageRaw,
            ], entry.value);
      if (rawSelector == null) continue;
      final plan = _compileSelector(rawSelector, responseFormat);
      if (plan == null) return null;
      fieldSelectors[entry.key] = rawSelector;
      fieldPlans[entry.key] = plan;
    }
    for (final required in requiredFields) {
      if (!fieldPlans.containsKey(required)) {
        _error('missing_selector', '阶段缺少必需字段选择器');
        return null;
      }
    }
    if (kind == StreamRuleStageKind.detail && fieldPlans.isEmpty) {
      _error('missing_selector', '详情阶段缺少字段选择器');
      return null;
    }

    final extraPlans = <String, StreamRuleFieldPlan>{};
    for (final entry in fieldsMap.entries) {
      if (knownAliases.contains(entry.key)) continue;
      final value = entry.value;
      if (value is! String || value.trim().isEmpty) continue;
      final plan = _compileSelector(value, responseFormat);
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
      bodyTemplate: rawBody,
      formBody: formBody,
      fieldSelectors: Map.unmodifiable(fieldSelectors),
      listSelector: listSelector,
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
        _error('unsupported_request_format', '不支持的请求模式');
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
        _error('unsupported_response_format', '不支持的响应模式');
        return null;
    }
  }

  bool _validateUrlTemplate(String template, Uri? baseUri) {
    if (template.length > StreamRuleUrlGuard.maxUrlLength ||
        RegExp(r'[\x00-\x20\x7f\\<>"]').hasMatch(template)) {
      _error('unsafe_url', '请求地址模板非法');
      return false;
    }
    if (StreamRuleSafety.containsDangerousValue(template) ||
        StreamRuleSafety.containsSecretValue(template)) {
      _error('dangerous_value', '请求地址模板包含受限内容');
      return false;
    }
    final hasPlaceholder = _templatePattern.hasMatch(template);
    final schemeMatch = RegExp(r'^([A-Za-z][A-Za-z0-9+.-]*):').firstMatch(template);
    if (schemeMatch != null) {
      final scheme = schemeMatch.group(1)!.toLowerCase();
      if (scheme != 'http' && scheme != 'https') {
        _error('unsafe_url', '仅允许 HTTP 或 HTTPS 地址');
        return false;
      }
    } else if (!hasPlaceholder &&
        (template.startsWith('//') || template.startsWith('/'))) {
      if (baseUri == null) {
        _error('missing_base_url', '相对地址需要基础地址');
        return false;
      }
    } else if (!hasPlaceholder && baseUri == null) {
      _error('missing_base_url', '相对地址需要基础地址');
      return false;
    }
    if (!hasPlaceholder) {
      try {
        StreamRuleUrlGuard.resolveUrl(template, baseUri: baseUri);
      } on StreamRuleFormatException {
        _error('unsafe_url', '请求地址不安全');
        return false;
      }
    }
    return true;
  }

  bool? _parseFormBodyType(String? raw) {
    if (raw == null || raw.trim().isEmpty) return false;
    switch (raw.trim().toLowerCase()) {
      case 'json':
        return false;
      case 'form':
      case 'urlencoded':
      case 'form-urlencoded':
      case 'application/x-www-form-urlencoded':
        return true;
      default:
        _error('unsupported_body_type', '不支持的请求体类型');
        return null;
    }
  }

  bool _validateBodyTemplate(Object? body) {
    if (body is! String && body is! Map && body is! List && body is! num && body is! bool) {
      _error('invalid_field', '请求体模板类型无效');
      return false;
    }
    final depth = _jsonDepth(body);
    if (depth > 16) {
      _error('body_too_deep', '请求体模板嵌套过深');
      return false;
    }
    final encoded = body is String ? body : jsonEncode(body);
    if (utf8.encode(encoded).length > 64 * 1024) {
      _error('body_too_large', '请求体模板过大');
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

  StreamRuleFieldPlan? _compileSelector(
    String raw,
    StreamRuleResponseFormat format,
  ) {
    final source = raw.trim();
    try {
      return switch (format) {
        StreamRuleResponseFormat.xpath =>
          StreamRuleXPathFieldPlan._(source, _XPathExpression.parse(source)),
        StreamRuleResponseFormat.api =>
          StreamRuleJsonFieldPlan._(source, _JsonPath.parse(source)),
      };
    } on _SelectorSyntaxException {
      _error('unsupported_selector', '不支持的选择器表达式');
      return null;
    }
  }

  void _error(String code, String message) {
    diagnostics.add(
      StreamRuleDiagnostic(code: code, message: message),
    );
  }
}

Map<String, Object?> _castMap(Object? value) {
  if (value is! Map) return const <String, Object?>{};
  final result = <String, Object?>{};
  for (final entry in value.entries) {
    if (entry.key is String) {
      result[entry.key as String] = entry.value;
    }
  }
  return result;
}

String? _firstString(
  List<Map<String, Object?>?> maps,
  List<String> keys,
) {
  for (final map in maps) {
    if (map == null) continue;
    for (final key in keys) {
      final value = map[key];
      if (value is String && value.trim().isNotEmpty) return value.trim();
    }
  }
  return null;
}

enum _DomKind { document, element, text, cdata, attribute }

final class _DomNode {
  _DomNode._(
    this.kind, {
    this.name = '',
    this.value = '',
    Map<String, String>? attributes,
    this.parent,
  })  : attributes = attributes ?? const <String, String>{},
        _attributeNodes = <String, _DomNode>{};

  factory _DomNode.document() => _DomNode._(_DomKind.document);

  factory _DomNode.element(
    String name,
    Map<String, String> attributes,
  ) {
    final node = _DomNode._(
      _DomKind.element,
      name: name.toLowerCase(),
      attributes: Map.unmodifiable(attributes),
    );
    for (final entry in node.attributes.entries) {
      final attribute = _DomNode._(
        _DomKind.attribute,
        name: entry.key,
        value: entry.value,
        parent: node,
      );
      node._attributeNodes[entry.key] = attribute;
    }
    return node;
  }

  factory _DomNode.text(String value) =>
      _DomNode._(_DomKind.text, value: value);

  factory _DomNode.cdata(String value) =>
      _DomNode._(_DomKind.cdata, value: value);

  final _DomKind kind;
  final String name;
  final String value;
  final Map<String, String> attributes;
  _DomNode? parent;
  final List<_DomNode> children = <_DomNode>[];
  final Map<String, _DomNode> _attributeNodes;

  bool get isDocument => kind == _DomKind.document;
  bool get isElement => kind == _DomKind.element;
  bool get isText => kind == _DomKind.text || kind == _DomKind.cdata;
  bool get isAttribute => kind == _DomKind.attribute;

  void addChild(_DomNode child) {
    child.parent = this;
    children.add(child);
  }

  _DomNode get root {
    var current = this;
    while (current.parent != null) {
      current = current.parent!;
    }
    return current;
  }

  String? attribute(String attributeName) {
    final lower = attributeName.toLowerCase();
    final direct = attributes[lower];
    if (direct != null) return direct;
    for (final entry in attributes.entries) {
      if (entry.key.toLowerCase() == lower) return entry.value;
    }
    return null;
  }

  _DomNode? attributeNode(String attributeName) {
    final lower = attributeName.toLowerCase();
    for (final entry in _attributeNodes.entries) {
      if (entry.key.toLowerCase() == lower) return entry.value;
    }
    return null;
  }

  List<_DomNode> get attributeNodes =>
      List.unmodifiable(_attributeNodes.values);

  String get rawValue {
    if (isAttribute || isText) return value;
    if (isDocument || isElement) return _collectInnerText();
    return '';
  }

  String _collectInnerText() {
    final buffer = StringBuffer();
    void visit(_DomNode node) {
      if (node.isText) {
        buffer.write(node.value);
        return;
      }
      for (final child in node.children) {
        visit(child);
      }
    }

    visit(this);
    return buffer.toString();
  }
}

List<_DomNode> _domDescendants(_DomNode node, {required bool includeSelf}) {
  final result = <_DomNode>[];
  void collect(_DomNode current, bool include) {
    if (include) result.add(current);
    for (final child in current.children) {
      collect(child, true);
    }
  }

  collect(node, includeSelf);
  return result;
}

List<_DomNode> _domDescendantElements(
  _DomNode node, {
  required bool includeSelf,
}) {
  if (node.isDocument) {
    final result = <_DomNode>[];
    void collect(_DomNode current) {
      if (current.isElement) result.add(current);
      for (final child in current.children) {
        collect(child);
      }
    }

    for (final child in node.children) {
      collect(child);
    }
    return result;
  }
  if (!node.isElement) return const <_DomNode>[];
  final result = <_DomNode>[];
  void collect(_DomNode current, bool include) {
    if (include && current.isElement) result.add(current);
    for (final child in current.children) {
      if (child.isElement) collect(child, true);
    }
  }

  collect(node, includeSelf);
  return result;
}

bool _matchesXPathTest(_DomNode node, String test) {
  if (test == 'node()') return true;
  if (test == 'text()') return node.isText;
  if (test == '*') return node.isElement;
  if (!node.isElement) return false;
  if (!test.contains(':')) return node.name == test.toLowerCase();
  final local = test.split(':').last.toLowerCase();
  return node.name == local || node.name.endsWith(':$local');
}

List<_DomNode> _domNodesFromXml(XmlDocument document) {
  final root = _DomNode.document();
  final stack = <(XmlNode, _DomNode)>[];
  for (final child in document.children.reversed) {
    stack.add((child, root));
  }
  while (stack.isNotEmpty) {
    final (xmlNode, parent) = stack.removeLast();
    if (xmlNode is XmlElement) {
      final attributes = <String, String>{};
      for (final attribute in xmlNode.attributes) {
        attributes[attribute.name.qualified.toLowerCase()] = attribute.value;
      }
      final element = _DomNode.element(xmlNode.name.qualified, attributes);
      parent.addChild(element);
      for (final child in xmlNode.children.reversed) {
        stack.add((child, element));
      }
    } else if (xmlNode is XmlCDATA) {
      parent.addChild(_DomNode.cdata(xmlNode.value));
    } else if (xmlNode is XmlText) {
      parent.addChild(_DomNode.text(xmlNode.value));
    }
  }
  return <_DomNode>[root];
}

_DomNode _domNodeFromXml(XmlDocument document) =>
    _domNodesFromXml(document).first;

_DomNode _domNodeFromHtml(html_dom.Document document) {
  final root = _DomNode.document();
  final stack = <(html_dom.Node, _DomNode)>[];
  for (final child in document.nodes.reversed) {
    stack.add((child, root));
  }
  while (stack.isNotEmpty) {
    final (htmlNode, parent) = stack.removeLast();
    if (htmlNode is html_dom.Element) {
      final tag = (htmlNode.localName ?? '').toLowerCase();
      final attributes = <String, String>{};
      for (final entry in htmlNode.attributes.entries) {
        attributes[entry.key.toString().toLowerCase()] = entry.value;
      }
      final element = _DomNode.element(tag, attributes);
      parent.addChild(element);
      for (final child in htmlNode.nodes.reversed) {
        stack.add((child, element));
      }
    } else if (htmlNode is html_dom.Text) {
      parent.addChild(_DomNode.text(htmlNode.data));
    } else if (htmlNode is html_dom.Comment) {
      // Comments are ignored by the layer used for rule extraction.
    }
  }
  return root;
}

void _validateDomTree(
  _DomNode root, {
  required int maxDepth,
  required int maxNodes,
}) {
  final stack = <(_DomNode, int)>[];
  for (final child in root.children.reversed) {
    stack.add((child, 1));
  }
  var nodes = 0;
  while (stack.isNotEmpty) {
    final (node, depth) = stack.removeLast();
    if (node.isElement && depth > maxDepth) {
      throw const StreamRuleFormatException('xml_depth_exceeded');
    }
    nodes += 1;
    if (nodes > maxNodes) {
      throw const StreamRuleFormatException('xml_node_limit');
    }
    if (node.isElement) {
      for (final child in node.children.reversed) {
        stack.add((child, depth + 1));
      }
    }
  }
}

final class _ExtractionDocument {
  _ExtractionDocument._dom(_DomNode document)
      : format = StreamRuleResponseFormat.xpath,
        _dom = document,
        _json = null;

  _ExtractionDocument._json(Object? json)
      : format = StreamRuleResponseFormat.api,
        _dom = null,
        _json = json;

  final StreamRuleResponseFormat format;
  final _DomNode? _dom;
  final Object? _json;

  List<Object?> selectList(StreamRuleFieldPlan plan) => selectListFrom(plan, null);

  List<Object?> selectListFrom(StreamRuleFieldPlan plan, Object? context) {
    if (plan is StreamRuleXPathFieldPlan) {
      final node = context == null ? _dom! : context as _DomNode;
      return plan._expression
          .evaluate(node, document: _dom)
          .cast<Object?>()
          .toList(growable: false);
    }
    final jsonPlan = plan as StreamRuleJsonFieldPlan;
    final values = jsonPlan._path.evaluate(_json, context);
    if (values.length == 1 && values.single is List) {
      return List<Object?>.from(values.single as List, growable: false);
    }
    return values;
  }

  String? selectField(
    StreamRuleFieldPlan plan,
    Object? context, {
    bool urlAsHref = false,
  }) {
    if (plan is StreamRuleXPathFieldPlan) {
      final nodes = plan._expression.evaluate(
        context as _DomNode,
        document: _dom,
      );
      if (nodes.isEmpty) return null;
      final node = nodes.first;
      if (urlAsHref && node.isElement) {
        for (final attribute in const <String>['href', 'src', 'data-src']) {
          final value = node.attribute(attribute);
          if (value != null && value.trim().isNotEmpty) return value.trim();
        }
        return node.rawValue.trim();
      }
      return node.rawValue.trim();
    }
    final jsonPlan = plan as StreamRuleJsonFieldPlan;
    final values = jsonPlan._path.evaluate(_json, context);
    if (values.isEmpty) return null;
    final value = values.first;
    if (value == null) return null;
    if (value is String) return value.trim();
    if (value is num || value is bool) return value.toString();
    return jsonEncode(value);
  }

  Object? selectRootValue(StreamRuleFieldPlan plan) {
    if (plan is StreamRuleXPathFieldPlan) {
      final nodes = plan._expression.evaluate(_dom!, document: _dom);
      if (nodes.isEmpty) return null;
      return nodes.first.rawValue;
    }
    final jsonPlan = plan as StreamRuleJsonFieldPlan;
    final values = jsonPlan._path.evaluate(_json, null);
    if (values.isEmpty) return null;
    return values.first;
  }

  Object? get rootContext => format == StreamRuleResponseFormat.xpath ? _dom! : _json;
}

final class StreamRuleAdapter {
  const StreamRuleAdapter({
    this.maxResponseBytes = 2 * 1024 * 1024,
    this.maxXmlDepth = 32,
    this.maxJsonDepth = 32,
    this.maxResponseNodes = 20000,
    this.maxItems = 500,
    this.maxChapters = 1000,
    this.maxPlayLines = 200,
    this.maxExtractedText = 2048,
  });

  final int maxResponseBytes;
  final int maxXmlDepth;
  final int maxJsonDepth;
  final int maxResponseNodes;
  final int maxItems;
  final int maxChapters;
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
  }) =>
      buildRequest(
        rule,
        StreamRuleStageKind.search,
        <String, String>{'keyword': keyword, 'page': '$page'},
      );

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
  }) =>
      buildRequest(
        rule,
        StreamRuleStageKind.play,
        <String, String>{
          'source': source,
          'roadNumber': '${chapter.roadNumber}',
          'roadIndex': '${chapter.roadIndex}',
          'episodeUrl': chapter.rawUrl ?? '',
        },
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
    final normalizedVariables = <String, String>{
      for (final entry in variables.entries)
        entry.key: entry.value,
    };
    final urlText = _substituteUrl(stage.urlTemplate, normalizedVariables);
    var uri = StreamRuleUrlGuard.resolveUrl(
      urlText,
      baseUri: rule.baseUri,
    );
    if (stage.queryTemplate.isNotEmpty) {
      final query = <String, String>{...uri.queryParameters};
      for (final entry in stage.queryTemplate.entries) {
        final value = entry.value;
        final raw = value is String
            ? _substituteRaw(value, normalizedVariables)
            : value.toString();
        query[entry.key] = raw;
      }
      uri = uri.replace(queryParameters: query);
    }

    final headers = <String, String>{};
    for (final entry in stage.headers.entries) {
      final value = _substituteRaw(entry.value, normalizedVariables);
      try {
        StreamRuleSafety.validateHeader(entry.key, value);
      } on StreamRuleFormatException {
        throw const StreamRuleFormatException('invalid_header');
      }
      headers[entry.key] = value;
    }

    Object? body;
    if (stage.bodyTemplate != null) {
      if (stage.formBody) {
        final template = stage.bodyTemplate;
        if (template is String) {
          body = _substituteFormString(template, normalizedVariables);
        } else if (template is Map) {
          final substituted = _substituteBody(template, normalizedVariables);
          body = _encodeFormBody(substituted);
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
        body = _substituteBody(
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
    StreamRuleTransportResponse response,
  ) {
    final stage = _stage(rule, StreamRuleStageKind.search);
    final document = _parseDocument(stage, response);
    final baseUri = _baseUriFor(rule, response);
    final contexts = _extractContexts(document, stage);
    if (contexts.length > maxItems) {
      throw const StreamRuleFormatException('too_many_items');
    }
    final items = <StreamRuleSearchItem>[];
    for (final context in contexts) {
      try {
        final name = _requireText(
          _cleanText(_extract(document, stage.fieldPlans['name'], context)),
        );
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
            final template = _substituteUrl(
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
      } on StreamRuleFormatException {
        continue;
      }
    }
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
      description:
          _cleanText(_extract(document, stage.fieldPlans['description'], context)),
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
    return switch (config.layout) {
      StreamRuleChapterLayout.itemList =>
        _parseLegacyChapterRoads(document, stage, baseUri),
      StreamRuleChapterLayout.xpathRoads =>
        _parseXPathChapterRoads(document, stage, config, baseUri),
      StreamRuleChapterLayout.apiNested =>
        _parseApiNestedChapterRoads(document, stage, config, baseUri),
      StreamRuleChapterLayout.apiDelimited =>
        _parseApiDelimitedChapterRoads(document, config, baseUri),
    };
  }

  List<StreamRuleChapterRoad> _parseLegacyChapterRoads(
    _ExtractionDocument document,
    CompiledStreamRuleStage stage,
    Uri? baseUri,
  ) {
    final contexts = _extractContexts(document, stage);
    if (contexts.length > maxChapters) {
      throw const StreamRuleFormatException('too_many_chapters');
    }
    final chapters = <StreamRuleChapter>[];
    for (final context in contexts) {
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
          name: name,
          rawUrl: _requireRaw(rawUrl),
          baseUri: baseUri,
          roadIndex: 0,
          roadNumber: 1,
          id: _cleanOptional(_extract(document, stage.fieldPlans['id'], context)),
          extra: _extractExtras(document, stage, context),
        ),
      );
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
    _ExtractionDocument document,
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
        final String rawName;
        final String rawUrl;
        if (node is _DomNode) {
          rawName = node.rawValue;
          rawUrl = node.isElement
              ? (node.attribute('href') ??
                  node.attribute('src') ??
                  node.rawValue)
              : node.rawValue;
        } else {
          rawName = node?.toString() ?? '';
          rawUrl = rawName;
        }
        final name = _requireText(_cleanText(rawName));
        episodes.add(
          _makeChapter(
            name: name,
            rawUrl: _requireRaw(rawUrl),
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

  List<StreamRuleChapterRoad> _parseApiNestedChapterRoads(
    _ExtractionDocument document,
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
      final episodeContexts = document.selectListFrom(episodesPlan, roadContext);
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
    _ExtractionDocument document,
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
    if (context is! _DomNode || !context.isElement) return '';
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
    for (final element in _domDescendantElements(context, includeSelf: false)) {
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

  List<StreamRulePlayLine> parsePlayResponse(
    CompiledStreamRule rule,
    StreamRuleTransportResponse response,
  ) {
    final stage = _stage(rule, StreamRuleStageKind.play);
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
      final url = StreamRuleUrlGuard.resolveUrl(
        _requireRaw(_extract(document, stage.fieldPlans['url'], context)),
        baseUri: baseUri,
      );
      lines.add(
        StreamRulePlayLine(
          name: name,
          url: url,
          id: _cleanOptional(_extract(document, stage.fieldPlans['id'], context)),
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

  _ExtractionDocument _parseDocument(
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
      return _ExtractionDocument._dom(_parseMarkup(body));
    }
    return _ExtractionDocument._json(_parseJson(body));
  }

  _DomNode _parseMarkup(String body) {
    if (_entityDeclaration.hasMatch(body) || _systemDoctype.hasMatch(body)) {
      throw const StreamRuleFormatException('external_entity_rejected');
    }
    _DomNode? document;
    try {
      document = _domNodeFromXml(XmlDocument.parse(body));
    } catch (_) {
      document = null;
    }
    if (document == null) {
      try {
        document = _domNodeFromHtml(html_parser.parse(body));
      } catch (_) {
        throw const StreamRuleFormatException('invalid_xml');
      }
    }
    _validateDomTree(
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
    if (rule.baseUri != null) return rule.baseUri;
    final finalUri = response.finalUri;
    if (finalUri != null && StreamRuleUrlGuard.isSafeUri(finalUri)) {
      return finalUri;
    }
    return null;
  }

  List<Object?> _extractContexts(
    _ExtractionDocument document,
    CompiledStreamRuleStage stage,
  ) {
    final plan = stage.listPlan;
    if (plan == null) {
      return <Object?>[document.rootContext];
    }
    return document.selectList(plan);
  }

  String? _extract(
    _ExtractionDocument document,
    StreamRuleFieldPlan? plan,
    Object? context, {
    bool urlAsHref = false,
  }) {
    if (plan == null) return null;
    return document.selectField(plan, context, urlAsHref: urlAsHref);
  }

  Map<String, String> _extractExtras(
    _ExtractionDocument document,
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
    final trimmed = raw.replaceAll(
      RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]'),
      '',
    ).trim();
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

  String _substituteUrl(String template, Map<String, String> variables) {
    final single = _templatePattern.firstMatch(template);
    if (single != null &&
        single.start == 0 &&
        single.end == template.length) {
      final name = _templateVariableName(single);
      final value = variables[name];
      if (value == null) {
        throw const StreamRuleFormatException('missing_template_variable');
      }
      return value;
    }
    return template.replaceAllMapped(_templatePattern, (match) {
      final name = _templateVariableName(match);
      final value = variables[name];
      if (value == null) {
        throw const StreamRuleFormatException('missing_template_variable');
      }
      return Uri.encodeComponent(value);
    });
  }

  String _substituteRaw(String template, Map<String, String> variables) {
    return template.replaceAllMapped(_templatePattern, (match) {
      final name = _templateVariableName(match);
      final value = variables[name];
      if (value == null) {
        throw const StreamRuleFormatException('missing_template_variable');
      }
      return value;
    });
  }

  String _substituteFormString(
    String template,
    Map<String, String> variables,
  ) {
    return template.replaceAllMapped(_templatePattern, (match) {
      final name = _templateVariableName(match);
      final value = variables[name];
      if (value == null) {
        throw const StreamRuleFormatException('missing_template_variable');
      }
      return Uri.encodeQueryComponent(value);
    });
  }

  String _encodeFormBody(Object? body) {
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
    return template.replaceAllMapped(_templatePattern, (match) {
      final name = _templateVariableName(match);
      final value = variables[name];
      if (value == null) {
        throw const StreamRuleFormatException('missing_template_variable');
      }
      final encoded = jsonEncode(value);
      return encoded.substring(1, encoded.length - 1);
    });
  }

  Object? _substituteBody(
    Object? template,
    Map<String, String> variables, {
    bool stringAsJsonText = false,
  }) {
    if (template is String) {
      return stringAsJsonText
          ? _substituteBodyString(template, variables)
          : _substituteRaw(template, variables);
    }
    if (template is List) {
      return <Object?>[
        for (final item in template) _substituteBody(item, variables),
      ];
    }
    if (template is Map) {
      final result = <String, Object?>{};
      for (final entry in template.entries) {
        final key = entry.key;
        if (key is! String) {
          throw const StreamRuleFormatException('unsupported_body_template');
        }
        if (_templatePattern.hasMatch(key)) {
          throw const StreamRuleFormatException('unsupported_body_template');
        }
        result[key] = _substituteBody(entry.value, variables);
      }
      return result;
    }
    return template;
  }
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
