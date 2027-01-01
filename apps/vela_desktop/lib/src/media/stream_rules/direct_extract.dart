import 'dart:convert';

import 'package:html/parser.dart' as html;

import 'diagnostics.dart';
import 'safety.dart';

// Accept data only. Never evaluate a script or follow an embedded player URL.
final _assignment = RegExp(
  r'(?:^|[;\s])(?:window\.)?(?:player_aaaa|player_data|playerConfig|config)\s*=\s*(?=\{)',
  caseSensitive: false,
);
final _media = RegExp(
  r'\.(?:mp4|m3u8|m4v|webm|mkv|mov|flv)$',
  caseSensitive: false,
);

Uri? extractDirectMedia(String body, Uri? base, {bool playerOnly = false}) {
  if (playerOnly) {
    // Accept only a literal top-level player assignment, never executable
    // expressions, nested recommendations, or a generic config/video tag.
    final assignment = RegExp(r'^(?:(?:var|let|const)\s+|window\.)?player_aaaa\s*=\s*(?=\{)');
    for (final script in html.parse(body).querySelectorAll('script:not([src])').take(64)) {
      final text = script.text.trim();
      final start = assignment.firstMatch(text)?.end;
      if (start == null) continue;
      final end = _objectEnd(text, start);
      if (end == null || !RegExp(r'^\s*;?\s*$').hasMatch(text.substring(end))) continue;
      try {
        final data = jsonDecode(text.substring(start, end));
        if (data is! Map || data['url'] is! String || (data['encrypt'] ?? 0).toString() != '0') continue;
        final uri = StreamRuleUrlGuard.resolveMediaUrl(data['url'] as String, baseUri: base);
        if (!uri.hasFragment && RegExp(r'\.(mp4|m3u8)$', caseSensitive: false).hasMatch(uri.path)) return uri;
      } on FormatException {
        continue;
      }
    }
    return null;
  }
  Uri? validate(String? value) {
    if (value == null) return null;
    try {
      final uri = StreamRuleUrlGuard.resolveMediaUrl(value, baseUri: base);
      if (!uri.hasFragment && _media.hasMatch(uri.path)) return uri;
    } on StreamRuleFormatException {
      // A later source can still be valid.
    }
    return null;
  }

  Uri? config(String text) {
    if (text.length > 65536) return null;
    try {
      for (final value in _urls(jsonDecode(text), 0)) {
        final result = validate(value);
        if (result != null) return result;
      }
    } on FormatException {
      return null;
    }
    return null;
  }

  final trimmed = body.trimLeft();
  if (trimmed.startsWith('https://') ||
      trimmed.startsWith('http://') ||
      trimmed.startsWith('/')) {
    final direct = validate(trimmed);
    if (direct != null) return direct;
  }
  if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
    return config(trimmed);
  }
  if (!RegExp(
    r'<(?:video|source|script)\b',
    caseSensitive: false,
  ).hasMatch(body)) {
    return null;
  }
  final doc = html.parse(body);
  for (final element
      in doc
          .querySelectorAll(
            'video[src], source[src], video[data-src], source[data-src]',
          )
          .take(32)) {
    if (element.parent?.localName == 'picture' ||
        element.parent?.localName == 'audio') {
      continue;
    }
    final result =
        validate(element.attributes['src']) ??
        validate(element.attributes['data-src']);
    if (result != null) return result;
  }
  for (final script in doc.querySelectorAll('script:not([src])').take(64)) {
    final text = script.text.trim();
    if (text.startsWith('{') || text.startsWith('[')) {
      final result = config(text);
      if (result != null) return result;
    }
    for (final m in _assignment.allMatches(text).take(8)) {
      final end = _objectEnd(text, m.end);
      if (end == null) continue;
      final result = config(text.substring(m.end, end));
      if (result != null) return result;
    }
  }
  return null;
}

int? _objectEnd(String text, int start) {
  var depth = 0;
  var quoted = false;
  for (var i = start; i < text.length && i - start < 65536; i++) {
    final c = text.codeUnitAt(i);
    if (quoted && c == 92) {
      i++;
      continue;
    }
    if (c == 34) quoted = !quoted;
    if (quoted) continue;
    if (c == 123 && ++depth > 32) return null;
    if (c == 125 && --depth == 0) return i + 1;
  }
  return null;
}

Iterable<String> _urls(Object? node, int depth) sync* {
  if (depth > 6) return;
  if (node is List) {
    for (final item in node.take(16)) {
      yield* _urls(item, depth + 1);
    }
  } else if (node is Map) {
    final raw = node['url'] ?? node['src'] ?? node['file'];
    if (raw is String && raw.length <= 16384) {
      try {
        final url = switch (node['encrypt']?.toString().trim()) {
          null || '0' => raw,
          '1' => Uri.decodeComponent(raw),
          '2' => Uri.decodeComponent(utf8.decode(base64.decode(raw.trim()))),
          _ => null,
        };
        if (url != null) yield url;
      } on FormatException {
        // Invalid encoding is a miss.
      } on ArgumentError {
        // Invalid percent escapes.
      }
    }
    for (final key in const [
      'player',
      'player_data',
      'config',
      'data',
      'sources',
      'video',
    ]) {
      if (node.containsKey(key)) yield* _urls(node[key], depth + 1);
    }
  }
}
