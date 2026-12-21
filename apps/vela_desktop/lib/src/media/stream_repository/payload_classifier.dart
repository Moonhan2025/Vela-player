import 'dart:convert';

enum StreamRepositoryPayloadKind { ruleIndex, singleRule, ruleBatch, webPage, unknown }

abstract final class StreamRepositoryPayloadClassifier {
  static final RegExp _htmlStart = RegExp(
    r'^\s*(?:<!doctype\s+html\b|<html\b|<head\b|<body\b|<script\b)',
    caseSensitive: false,
  );

  static StreamRepositoryPayloadKind classifyBytes(
    List<int> bytes, {
    String? contentType,
  }) =>
      classifyText(
        utf8.decode(bytes, allowMalformed: true),
        contentType: contentType,
      );

  static StreamRepositoryPayloadKind classifyText(
    String text, {
    String? contentType,
  }) {
    if (contentType != null &&
        contentType.toLowerCase().contains('text/html')) {
      return StreamRepositoryPayloadKind.webPage;
    }
    final trimmed = (text.startsWith('\uFEFF') ? text.substring(1) : text)
        .trimLeft();
    if (_htmlStart.hasMatch(trimmed)) {
      return StreamRepositoryPayloadKind.webPage;
    }
    if (trimmed.isEmpty) return StreamRepositoryPayloadKind.unknown;
    final Object? decoded;
    try {
      decoded = jsonDecode(trimmed);
    } catch (_) {
      return StreamRepositoryPayloadKind.unknown;
    }
    return _classifyDecoded(decoded);
  }

  static StreamRepositoryPayloadKind _classifyDecoded(Object? decoded) {
    if (decoded is List) {
      if (decoded.isEmpty) return StreamRepositoryPayloadKind.ruleIndex;
      var allMaps = true;
      var anyRule = false;
      var allRule = true;
      var allIndexEntries = true;
      for (final item in decoded) {
        if (item is! Map) {
          allMaps = false;
          break;
        }
        final rule = _looksLikeRule(item);
        if (rule) {
          anyRule = true;
        } else {
          allRule = false;
        }
        if (!item.containsKey('name') || !item.containsKey('version')) {
          allIndexEntries = false;
        }
      }
      if (!allMaps) return StreamRepositoryPayloadKind.unknown;
      if (anyRule) {
        return allRule
            ? StreamRepositoryPayloadKind.ruleBatch
            : StreamRepositoryPayloadKind.unknown;
      }
      return allIndexEntries
          ? StreamRepositoryPayloadKind.ruleIndex
          : StreamRepositoryPayloadKind.unknown;
    }
    if (decoded is Map) {
      if (_looksLikeRule(decoded)) {
        return StreamRepositoryPayloadKind.singleRule;
      }
      if (decoded.containsKey('collections')) {
        return StreamRepositoryPayloadKind.ruleIndex;
      }
      if (decoded['rules'] is List ||
          decoded['sources'] is List ||
          decoded['data'] is List ||
          decoded['items'] is List ||
          decoded['entries'] is List) {
        return StreamRepositoryPayloadKind.ruleIndex;
      }
      return StreamRepositoryPayloadKind.unknown;
    }
    return StreamRepositoryPayloadKind.unknown;
  }

  static bool _looksLikeRule(Map<dynamic, dynamic> map) {
    const keys = <String>{
      'searchURL',
      'searchApiConfig',
      'chapterApiConfig',
      'chapterRoads',
      'chapterResult',
      'searchList',
      'searchName',
      'searchResult',
      'baseURL',
      'baseUrl',
      'search',
      'detail',
      'chapter',
      'play',
    };
    final normalized = keys.map((k) => k.toLowerCase()).toSet();
    return map.keys.whereType<String>().any(
      (k) => normalized.contains(k.toLowerCase().replaceAll('_', '')),
    );
  }
}

bool hasRepositoryHtmlStart(String text) =>
    StreamRepositoryPayloadClassifier._htmlStart.hasMatch(text);

StreamRepositoryPayloadKind classifyDecodedRepositoryPayload(Object? decoded) =>
    StreamRepositoryPayloadClassifier._classifyDecoded(decoded);
