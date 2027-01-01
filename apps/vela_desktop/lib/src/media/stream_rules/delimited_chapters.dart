import 'dart:math' show max;

import 'diagnostics.dart';
import 'models.dart';
import 'safety.dart';
import 'selectors.dart';

typedef DelimitedEpisode = ({int slot, String name, String url});
typedef DelimitedRoad = ({String name, List<DelimitedEpisode> episodes});

// A selector addresses one field. Keep an array in that field intact, and
// reject multiple matches rather than selecting an arbitrary first road.
Object? _field(ExtractionDocument document, StreamRuleFieldPlan? plan) {
  if (plan is! StreamRuleJsonFieldPlan) {
    throw const StreamRuleFormatException('stage_not_compiled');
  }
  final values = plan.evaluate(
    document.rootContext,
    null,
    SelectorBudget(
      maxSteps: 50000,
      maxResults: 20000,
      onExceeded: () => document.onDiagnostic?.call(
        StreamRuleDiagnostic(
          code: 'selector_budget_exceeded',
          message: '选择器超出执行预算',
          stage: plan.stage,
          field: plan.field,
        ),
      ),
    ),
  );
  if (values.length > 1) throw const StreamRuleFormatException('invalid_field');
  return values.firstOrNull;
}

// Charge empty slots too. A delimiter bomb must stop before allocating a
// list proportional to the response size.
Iterable<String> _segments(String text, String separator, int limit) sync* {
  var start = 0;
  for (var count = 0; count < limit; count++) {
    final end = text.indexOf(separator, start);
    if (end < 0) {
      yield text.substring(start);
      return;
    }
    yield text.substring(start, end);
    start = end + separator.length;
  }
  throw const StreamRuleFormatException('too_many_chapters');
}

List<String> _roads(Object? value, String separator, int limit, {required bool names}) {
  if (value == null) {
    if (names) return const [];
    throw const StreamRuleFormatException('missing_field');
  }
  if (value is String) return _segments(value, separator, limit).toList();
  if (value is! List) throw const StreamRuleFormatException('invalid_field');
  if (value.length > limit) throw const StreamRuleFormatException('too_many_chapters');
  return [
    for (final item in value)
      if (item is String)
        item
      else if (names && item == null)
        ''
      else
        throw const StreamRuleFormatException('invalid_field'),
  ];
}

DelimitedEpisode _episode(String segment, String separator, int slot) {
  if (StreamRuleSafety.containsDangerousValue(segment)) {
    throw const StreamRuleFormatException('unsafe_url');
  }
  final split = segment.indexOf(separator);
  // A bare HTTPS URL can itself contain the field delimiter (notably ':').
  // A bare title or number is never sufficient evidence of a relative path.
  final absolute = segment.toLowerCase().startsWith('https://');
  final path = segment.startsWith('/') || segment.startsWith('./') || segment.startsWith('../');
  if (split < 0 || separator == ':' && (absolute || path)) {
    if (!absolute &&
        !path &&
        !RegExp(r'^[\w.-]+/[^/]').hasMatch(segment) &&
        !RegExp(r'^[\w.-]+\.(mp4|m3u8)(\?|$)', caseSensitive: false).hasMatch(segment)) {
      throw const StreamRuleFormatException('missing_field');
    }
    return (slot: slot, name: segment, url: segment);
  }
  return (slot: slot, name: segment.substring(0, split), url: segment.substring(split + separator.length));
}

Iterable<DelimitedRoad> delimitedRoads(
  ExtractionDocument document,
  StreamRuleChapterConfig config,
  int limit,
) sync* {
  final road = config.roadSeparator;
  final episode = config.episodeSeparator;
  final field = config.fieldSeparator;
  if (road == null ||
      road.isEmpty ||
      episode == null ||
      episode.isEmpty ||
      field == null ||
      field.isEmpty) {
    throw const StreamRuleFormatException('stage_not_compiled');
  }
  final names = _roads(_field(document, config.roadNamesPlan), road, limit, names: true);
  final rows = _roads(_field(document, config.roadEpisodesPlan), road, limit, names: false);
  var remaining = limit;
  for (var index = 0; index < max(names.length, rows.length); index++) {
    final episodes = <DelimitedEpisode>[];
    if (index < rows.length && rows[index].isNotEmpty) {
      for (final (slot, segment) in _segments(rows[index], episode, remaining).indexed) {
        remaining--;
        if (segment.isNotEmpty) episodes.add(_episode(segment.trim(), field, slot));
      }
    }
    yield (name: index < names.length ? names[index] : '', episodes: episodes);
  }
}
