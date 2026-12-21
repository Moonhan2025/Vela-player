import 'dart:convert';

import 'diagnostics.dart';
import 'dom.dart';
import 'xpath_evaluator.dart';
import 'xpath_parser.dart';

sealed class StreamRuleFieldPlan {
  const StreamRuleFieldPlan(this.source);

  final String source;
}

final class StreamRuleXPathFieldPlan extends StreamRuleFieldPlan {
  StreamRuleXPathFieldPlan._(super.source, this._expression);

  final XPathExpression _expression;
}

final class StreamRuleJsonFieldPlan extends StreamRuleFieldPlan {
  StreamRuleJsonFieldPlan._(super.source, this._path);

  final _JsonPath _path;
}

final class _JsonSegment {
  const _JsonSegment.key(this.key) : index = null, wildcard = false;

  const _JsonSegment.index(this.index) : key = null, wildcard = false;

  const _JsonSegment.wildcard() : key = null, index = null, wildcard = true;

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
      throw const SelectorSyntaxException();
    }
    var index = 0;
    var absolute = false;
    if (source.startsWith(r'$')) {
      absolute = true;
      index = 1;
      if (source.length > 1 && !'.['.contains(source[1])) {
        throw const SelectorSyntaxException();
      }
    }
    final segments = <_JsonSegment>[];
    while (index < source.length) {
      if (source[index] == '.') {
        index += 1;
        if (index >= source.length) throw const SelectorSyntaxException();
      }
      if (source[index] == '[') {
        final close = source.indexOf(']', index + 1);
        if (close < 0) throw const SelectorSyntaxException();
        final content = source.substring(index + 1, close).trim();
        if (content.isEmpty || content == '*') {
          segments.add(const _JsonSegment.wildcard());
        } else if (RegExp(r'^[0-9]+$').hasMatch(content) &&
            int.tryParse(content) != null) {
          final parsed = int.parse(content);
          if (parsed < 0) throw const SelectorSyntaxException();
          segments.add(_JsonSegment.index(parsed));
        } else if (content.length >= 2 &&
            ((content.startsWith("'") && content.endsWith("'")) ||
                (content.startsWith('"') && content.endsWith('"')))) {
          final key = content.substring(1, content.length - 1);
          if (key.isEmpty || key.contains(content[0])) {
            throw const SelectorSyntaxException();
          }
          segments.add(_JsonSegment.key(key));
        } else if (RegExp(r'^[A-Za-z_$][A-Za-z0-9_$-]*$').hasMatch(content)) {
          segments.add(_JsonSegment.key(content));
        } else {
          throw const SelectorSyntaxException();
        }
        index = close + 1;
        if (index < source.length &&
            source[index] != '.' &&
            source[index] != '[') {
          throw const SelectorSyntaxException();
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
        throw const SelectorSyntaxException();
      }
      segments.add(_JsonSegment.key(key));
      if (index < source.length && source[index] == '.') {
        index += 1;
        if (index < source.length && source[index] == '.') {
          throw const SelectorSyntaxException();
        }
        if (index >= source.length) throw const SelectorSyntaxException();
      } else if (index < source.length && source[index] == '[') {
        // Loop handles the bracket segment.
      } else if (index < source.length) {
        throw const SelectorSyntaxException();
      }
    }
    if (!absolute && segments.isEmpty) throw const SelectorSyntaxException();
    return _JsonPath(source, absolute, List.unmodifiable(segments));
  }

  List<Object?> evaluate(Object? root, Object? context) {
    if (absolute) {
      final result = _walk(root);
      // Legacy K1 row fields used $.field for an item-local property.
      if (result.isNotEmpty ||
          context == null ||
          segments.isEmpty ||
          !source.startsWith(r'$.') ||
          segments.first.key == null ||
          root is Map && root.containsKey(segments.first.key)) {
        return result;
      }
    }
    return _walk(context ?? root);
  }

  List<Object?> _walk(Object? start) {
    var current = <Object?>[start];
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

final class ExtractionDocument {
  ExtractionDocument.unavailable()
    : format = StreamRuleResponseFormat.api,
      _dom = null,
      _json = null,
      unavailable = true;

  final bool unavailable;

  ExtractionDocument.dom(DomNode document)
    : unavailable = false,
      format = StreamRuleResponseFormat.xpath,
      _dom = document,
      _json = null;

  ExtractionDocument.json(Object? json)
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
    if (plan is StreamRuleXPathFieldPlan) {
      final node = context == null ? _dom! : context as DomNode;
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
      final nodes = plan._expression.evaluateValue(
        (context as DomNode?) ?? _dom!,
        document: _dom,
      );
      if (nodes is! List<DomNode>) return nodes?.toString().trim();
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
      final nodes = plan._expression.evaluateValue(_dom!, document: _dom);
      if (nodes is! List<DomNode>) return nodes;
      if (nodes.isEmpty) return null;
      return nodes.first.rawValue;
    }
    final jsonPlan = plan as StreamRuleJsonFieldPlan;
    final values = jsonPlan._path.evaluate(_json, null);
    if (values.isEmpty) return null;
    return values.first;
  }

  Object? get rootContext =>
      format == StreamRuleResponseFormat.xpath ? _dom! : _json;
}

StreamRuleFieldPlan parseFieldPlan(
  String source,
  StreamRuleResponseFormat format,
) {
  return switch (format) {
    StreamRuleResponseFormat.xpath => StreamRuleXPathFieldPlan._(
      source,
      XPathExpression.parse(source),
    ),
    StreamRuleResponseFormat.api => StreamRuleJsonFieldPlan._(
      source,
      _JsonPath.parse(source),
    ),
  };
}
