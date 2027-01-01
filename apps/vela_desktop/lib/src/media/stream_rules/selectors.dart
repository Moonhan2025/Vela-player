import 'dart:convert';

import 'diagnostics.dart';
import 'dom.dart';
import 'xpath_evaluator.dart';
import 'xpath_parser.dart';

sealed class StreamRuleFieldPlan {
  const StreamRuleFieldPlan(this.source, this.stage, this.field);

  final StreamRuleStageKind? stage;
  final String? field;

  final String source;
}

final class StreamRuleXPathFieldPlan extends StreamRuleFieldPlan {
  StreamRuleXPathFieldPlan._(super.source, super.stage, super.field, this._expression);

  final XPathExpression _expression;
}

final class StreamRuleJsonFieldPlan extends StreamRuleFieldPlan {
  StreamRuleJsonFieldPlan._(super.source, super.stage, super.field, this._paths);
  final List<_JsonPath> _paths;

  List<Object?> evaluate(Object? root, Object? context, SelectorBudget budget) {
    for (final path in _paths) {
      budget.consume();
      final result = path.evaluate(root, context, budget);
      if (_paths.length == 1) return result;
      if (result.isEmpty) continue;
      final first = result.first;
      if (first is String) budget.consume(first.length);
      if (first == null || first is String && first.trim().isEmpty ||
          first is List && first.isEmpty) {
        continue;
      }
      return result;
    }
    return const [];
  }
}

final class _JsonSegment {
  const _JsonSegment({this.key, this.index, this.recursive = false,
      this.slice, this.filter, this.literal});
  final String? key;
  final int? index;
  final bool recursive;
  final (int?, int?, int)? slice;
  final String? filter;
  final Object? literal;
}

final class _JsonPath {
  const _JsonPath(this.source, this.absolute, this.segments);

  final String source;
  final bool absolute;
  final List<_JsonSegment> segments;

  static int _integer(String text) {
    final value = RegExp(r'^-?[0-9]+$').hasMatch(text) ? int.tryParse(text) : null;
    if (value == null || value < -2147483648 || value > 2147483647) {
      throw const SelectorSyntaxException();
    }
    return value;
  }

  static _JsonSegment _bracket(String text) {
    if (text.isEmpty || text == '*') return const _JsonSegment();
    if (text.startsWith('?')) {
      final match = RegExp(
        r'''^\?\(\s*@\.([a-zA-Z_][\w-]*)\s*==\s*('[^'\x5c]*'|"[^"\x5c]*"|true|false|null|-?\d+(?:\.\d+)?)\s*\)$''',
      ).firstMatch(text);
      if (match == null) throw const SelectorSyntaxException();
      final raw = match[2]!;
      final Object? literal;
      try {
        literal = raw.startsWith("'") ? raw.substring(1, raw.length - 1) : jsonDecode(raw);
      } on FormatException {
        throw const SelectorSyntaxException();
      }
      if (literal is num && !literal.isFinite) throw const SelectorSyntaxException();
      return _JsonSegment(filter: match[1], literal: literal);
    }
    if (text.startsWith("'") || text.startsWith('"')) {
      if (text.length < 3 || !text.endsWith(text[0])) throw const SelectorSyntaxException();
      final key = text.substring(1, text.length - 1);
      if (key.contains(text[0])) throw const SelectorSyntaxException();
      return _JsonSegment(key: key);
    }
    if (text.contains(':')) {
      final parts = text.split(':');
      if (parts.length > 3) throw const SelectorSyntaxException();
      final step = parts.length == 2 || parts.last.isEmpty ? 1 : _integer(parts.last);
      if (step == 0) throw const SelectorSyntaxException();
      return _JsonSegment(slice: (
        parts.first.isEmpty ? null : _integer(parts.first),
        parts[1].isEmpty ? null : _integer(parts[1]), step,
      ));
    }
    if (RegExp(r'^[A-Za-z_$][A-Za-z0-9_$-]*$').hasMatch(text)) {
      return _JsonSegment(key: text);
    }
    return _JsonSegment(index: _integer(text));
  }

  static _JsonPath parse(String raw) {
    final source = raw.trim();
    if (source.isEmpty || raw.length > 512) throw const SelectorSyntaxException();
    var nesting = 0;
    String? quote;
    for (var offset = 0; offset < source.length; offset++) {
      final char = source[offset];
      if (quote != null) {
        if (char == quote) quote = null;
      } else if (char == "'" || char == '"') {
        quote = char;
      } else if (char == '[' || char == '(') {
        if (++nesting > 16) throw const SelectorSyntaxException('selector_depth_exceeded');
      } else if (char == ']' || char == ')') {
        nesting--;
      }
    }
    if (nesting != 0 || quote != null) throw const SelectorSyntaxException();
    final absolute = source.startsWith(r'$');
    var i = absolute ? 1 : 0;
    final segments = <_JsonSegment>[];
    while (i < source.length) {
      if (segments.length >= 64) throw const SelectorSyntaxException('selector_budget_exceeded');
      if (source[i] == '[') {
        final end = source.indexOf(']', i + 1);
        if (end < 0) throw const SelectorSyntaxException();
        segments.add(_bracket(source.substring(i + 1, end).trim()));
        i = end + 1;
        continue;
      }
      final recursive = source.startsWith('..', i);
      if (source[i] == '.') {
        i += recursive ? 2 : 1;
      } else if (i != 0) {
        throw const SelectorSyntaxException();
      }
      final start = i;
      while (i < source.length && !'.['.contains(source[i])) {
        i++;
      }
      final key = source.substring(start, i);
      if (recursive && key == '*') {
        segments.add(const _JsonSegment(recursive: true));
      } else {
        if (!RegExp(r'^[a-zA-Z0-9_$-]+$').hasMatch(key)) throw const SelectorSyntaxException();
        segments.add(_JsonSegment(key: key, recursive: recursive));
      }
    }
    return _JsonPath(source, absolute, segments);
  }

  List<Object?> evaluate(Object? root, Object? context, SelectorBudget budget) {
    if (absolute) {
      final result = _walk(root, budget);
      if (result.isNotEmpty || context == null || identical(context, root) ||
          segments.isEmpty || !source.startsWith(r'$.') || segments.first.recursive ||
          segments.first.key == null || root is Map && root.containsKey(segments.first.key)) {
        return result;
      }
    }
    return _walk(context ?? root, budget);
  }

  List<Object?> _walk(Object? start, SelectorBudget budget) {
    var current = <Object?>[start];
    for (final segment in segments) {
      final next = <Object?>[];
      void add(Object? item) {
        budget.checkResults(next.length + 1);
        next.add(item);
      }

      for (final value in current) {
        budget.consume();
        if (segment.recursive) {
          final stack = <Object?>[value];
          while (stack.isNotEmpty) {
            budget.consume();
            final node = stack.removeLast();
            if (node is! List && node is! Map) continue;
            if (segment.key != null && node is Map && node.containsKey(segment.key)) {
              add(node[segment.key]);
            }
            final Iterable<Object?> children = node is List ? node : (node as Map).values;
            budget.consume(children.length);
            budget.checkResults(stack.length + children.length);
            final offset = stack.length;
            for (final child in children) {
              if (segment.key == null) add(child);
              if (child is List || child is Map) stack.add(child);
            }
            // Visit sibling containers in source order without recursive calls.
            for (int i = offset, j = stack.length - 1; i < j; i++, j--) {
              final tmp = stack[i];
              stack[i] = stack[j];
              stack[j] = tmp;
            }
          }
        } else if (segment.filter != null) {
          if (value is! List) continue;
          for (final item in value) {
            budget.consume(2);
            if (item is Map && item.containsKey(segment.filter) &&
                item[segment.filter] == segment.literal) {
              add(item);
            }
          }
        } else if (segment.slice != null) {
          if (value is! List) continue;
          final (start, end, step) = segment.slice!;
          final n = value.length;
          int bound(int v) => (v < 0 ? n + v : v).clamp(
              step > 0 ? 0 : -1, step > 0 ? n : n - 1);
          final first = start == null ? (step > 0 ? 0 : n - 1) : bound(start);
          final stop = end == null ? (step > 0 ? n : -1) : bound(end);
          for (var i = first; step > 0 ? i < stop : i > stop; i += step) {
            budget.consume();
            add(value[i]);
          }
        } else if (segment.index != null) {
          if (value is! List) continue;
          var i = segment.index!;
          if (i < 0) i += value.length;
          if (i >= 0 && i < value.length) add(value[i]);
        } else if (segment.key != null) {
          if (value is Map && value.containsKey(segment.key)) add(value[segment.key]);
        } else if (value is List || value is Map) {
          final Iterable<Object?> children = value is List ? value : (value as Map).values;
          budget.consume(children.length);
          budget.checkResults(next.length + children.length);
          next.addAll(children);
        }
      }
      current = next;
      if (current.isEmpty) break;
    }
    return current;
  }
}

final class ExtractionDocument {
  final void Function(StreamRuleDiagnostic)? onDiagnostic;
  final _response = SelectorBudget(maxSteps: 500000, maxResults: 20000);
  SelectorBudget _budget(StreamRuleFieldPlan plan) => SelectorBudget(
    maxSteps: plan is StreamRuleXPathFieldPlan ? 100000 : 50000,
    maxResults: 20000, parent: _response,
    onExceeded: () => onDiagnostic?.call(StreamRuleDiagnostic(
      code: 'selector_budget_exceeded', message: '选择器超出执行预算',
      stage: plan.stage, field: plan.field,
    )),
  );

  ExtractionDocument.unavailable({this.onDiagnostic})
    : format = StreamRuleResponseFormat.api,
      _dom = null,
      _json = null,
      unavailable = true;

  final bool unavailable;

  ExtractionDocument.dom(DomNode document, {this.onDiagnostic})
    : unavailable = false,
      format = StreamRuleResponseFormat.xpath,
      _dom = document,
      _json = null;

  ExtractionDocument.json(Object? json, {this.onDiagnostic})
    : unavailable = false,
      format = StreamRuleResponseFormat.api,
      _dom = null,
      _json = json;

  final StreamRuleResponseFormat format;
  final DomNode? _dom;
  final Object? _json;

  List<Object?> selectList(StreamRuleFieldPlan plan) =>
      selectListFrom(plan, null);

  List<Object?> selectListFrom(StreamRuleFieldPlan plan, Object? context) {
    final budget = _budget(plan);
    if (plan is StreamRuleXPathFieldPlan) {
      final node = context == null ? _dom! : context as DomNode;
      return plan._expression
          .evaluate(node, document: _dom, budget: budget)
          .cast<Object?>()
          .toList(growable: false);
    }
    final jsonPlan = plan as StreamRuleJsonFieldPlan;
    final values = jsonPlan.evaluate(_json, context, budget);
    if (values.length == 1 && values.single is List) {
      final length = (values.single as List).length;
      budget.checkResults(length);
      budget.consume(length);
      return List<Object?>.from(values.single as List, growable: false);
    }
    return values;
  }

  String? selectScalar(StreamRuleFieldPlan plan, Object? context) {
    final budget = _budget(plan);
    final values = (plan as StreamRuleJsonFieldPlan).evaluate(_json, context, budget);
    if (values.length != 1) return null;
    final value = values.first;
    if (value is! String && value is! num && value is! bool) return null;
    if (value is String) budget.consume(value.length);
    return value.toString().trim();
  }

  String? selectField(
    StreamRuleFieldPlan plan,
    Object? context, {
    bool urlAsHref = false,
  }) {
    final budget = _budget(plan);
    if (plan is StreamRuleXPathFieldPlan) {
      final nodes = plan._expression.evaluateValue(
        (context as DomNode?) ?? _dom!,
        document: _dom, budget: budget,
      );
      if (nodes is! List<DomNode>) return nodes?.toString().trim();
      if (nodes.isEmpty) return null;
      final node = nodes.first;
      if (urlAsHref && node.isElement) {
        for (final attribute in const <String>['href', 'src', 'data-src']) {
          budget.consume(node.attributes.length);
          final value = node.attribute(attribute);
          if (value != null) budget.consume(value.length);
          if (value != null && value.trim().isNotEmpty) return value.trim();
        }
        return node.readValue(budget).trim();
      }
      return node.readValue(budget).trim();
    }
    final jsonPlan = plan as StreamRuleJsonFieldPlan;
    final values = jsonPlan.evaluate(_json, context, budget);
    if (values.isEmpty) return null;
    final value = values.first;
    if (value == null) return null;
    if (value is String) {
      budget.consume(value.length);
      return value.trim();
    }
    if (value is num || value is bool) return value.toString();
    void charge(Object? item) {
      budget.consume(item is String ? item.length + 1 : 1);
      if (item is List) {
        for (final child in item) {
          charge(child);
        }
      } else if (item is Map) {
        for (final entry in item.entries) {
          charge(entry.key);
          charge(entry.value);
        }
      }
    }
    charge(value);
    return jsonEncode(value);
  }

  Object? selectRootValue(StreamRuleFieldPlan plan) {
    final budget = _budget(plan);
    if (plan is StreamRuleXPathFieldPlan) {
      final nodes = plan._expression.evaluateValue(_dom!, document: _dom, budget: budget);
      if (nodes is! List<DomNode>) return nodes;
      if (nodes.isEmpty) return null;
      return nodes.first.readValue(budget);
    }
    final jsonPlan = plan as StreamRuleJsonFieldPlan;
    final values = jsonPlan.evaluate(_json, null, budget);
    if (values.isEmpty) return null;
    return values.first;
  }

  String nodeText(DomNode node) => node.readValue(
      SelectorBudget(maxSteps: 100000, maxResults: 20000, parent: _response));

  Object? get rootContext =>
      format == StreamRuleResponseFormat.xpath ? _dom! : _json;
}

StreamRuleFieldPlan parseFieldPlan(Object source, StreamRuleResponseFormat format, {
  StreamRuleStageKind? stage, String? field,
}) {
  if (format == StreamRuleResponseFormat.xpath) {
    if (source is! String) throw const SelectorSyntaxException();
    return StreamRuleXPathFieldPlan._(source, stage, field, XPathExpression.parse(source));
  }
  final branches = source is List ? source : [source];
  if (branches.isEmpty || branches.length > 4) throw const SelectorSyntaxException();
  final paths = <_JsonPath>[];
  var length = 0, nodes = 0, steps = 0, recursive = 0;
  for (final branch in branches) {
    if (branch is! String) throw const SelectorSyntaxException();
    length += branch.length;
    final path = _JsonPath.parse(branch);
    paths.add(path);
    nodes++;
    for (final segment in path.segments) {
      steps++;
      nodes += segment.filter != null ? 4 : segment.slice != null ? 4 : 1;
      if (segment.recursive) recursive++;
    }
    if (length > 512 || steps > 64 || nodes > 128 || recursive > 2) {
      throw const SelectorSyntaxException('selector_budget_exceeded');
    }
  }
  return StreamRuleJsonFieldPlan._(paths.first.source, stage, field, paths);
}
