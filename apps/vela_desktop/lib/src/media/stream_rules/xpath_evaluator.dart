import 'dom.dart';
import 'xpath_parser.dart';

final class _XPathEvalContext {
  const _XPathEvalContext({
    required this.document,
    required this.node,
    required this.position,
    required this.size,
  });

  final DomNode document;
  final DomNode node;
  final int position;
  final int size;
}

final class XPathExpression {
  const XPathExpression._(this.source, this._ast);

  final String source;
  final XPathAst _ast;

  static XPathExpression parse(String raw) {
    final source = raw.trim();
    if (source.isEmpty || source.length > 2048) {
      throw const SelectorSyntaxException();
    }
    try {
      final ast = XPathParser(source).parse();
      return XPathExpression._(source, ast);
    } on SelectorSyntaxException {
      rethrow;
    } catch (_) {
      throw const SelectorSyntaxException();
    }
  }

  List<DomNode> evaluate(DomNode context, {DomNode? document}) {
    final value = evaluateValue(context, document: document);
    return value is List<DomNode> ? value : const [];
  }

  Object? evaluateValue(DomNode context, {DomNode? document}) {
    final doc = document ?? context.root;
    final value = _evalXPathAst(
      _ast,
      _XPathEvalContext(document: doc, node: context, position: 1, size: 1),
    );
    return value;
  }
}

Object? _evalXPathAst(XPathAst ast, _XPathEvalContext context) {
  if (ast is XPathLiteralAst) return ast.value;
  if (ast is XPathNumberAst) return ast.value;
  if (ast is XPathPathAst) return _evalXPathPath(ast, context);
  if (ast is XPathFilterAst) {
    final input = _evalXPathAst(ast.input, context);
    if (input is! List<DomNode>) return const <DomNode>[];
    var nodes = input;
    for (final predicate in ast.predicates) {
      nodes = _applyXPathPredicate(nodes, predicate, context.document);
    }
    final tail = ast.tail;
    if (tail is! XPathPathAst) return nodes;
    final relative = XPathPathAst(
      absolute: false,
      descendantStart: false,
      steps: tail.steps,
    );
    return <DomNode>{
      for (final node in nodes)
        ..._evalXPathPath(
          relative,
          _XPathEvalContext(
            document: context.document,
            node: node,
            position: 1,
            size: 1,
          ),
        ),
    }.toList();
  }
  if (ast is XPathUnionAst) {
    final result = <DomNode>[];
    final seen = <DomNode>{};
    for (final branch in ast.branches) {
      final value = _evalXPathAst(branch, context);
      final nodes = value is List<DomNode>
          ? value
          : (value is DomNode ? <DomNode>[value] : const <DomNode>[]);
      for (final node in nodes) {
        if (seen.add(node)) result.add(node);
      }
    }
    return result;
  }
  if (ast is XPathUnaryAst) {
    final value = _xpathNumberValue(_evalXPathAst(ast.operand, context));
    return ast.operator == '-' ? -value : value;
  }
  if (ast is XPathFunctionAst) return _evalXPathFunction(ast, context);
  if (ast is XPathBinaryAst) {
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

List<DomNode> _evalXPathPath(XPathPathAst path, _XPathEvalContext context) {
  if (path.steps.isEmpty) return <DomNode>[context.node];
  final relativeDoubleSlash =
      path.absolute && path.descendantStart && context.node.isElement;
  var current = <DomNode>[
    path.absolute && !relativeDoubleSlash ? context.document : context.node,
  ];
  for (var stepIndex = 0; stepIndex < path.steps.length; stepIndex++) {
    final step = path.steps[stepIndex];
    final next = <DomNode>[];
    for (final node in current) {
      var candidates = _xpathStepCandidates(
        node,
        step,
        includeSelf:
            stepIndex == 0 &&
            step.axis == XPathAxis.descendant &&
            node.isDocument,
      );
      for (final predicate in step.predicates) {
        candidates = _applyXPathPredicate(
          candidates,
          predicate,
          context.document,
        );
        if (candidates.isEmpty) break;
      }
      next.addAll(candidates);
    }
    current = next.toSet().toList();
    if (current.isEmpty) break;
  }
  return current;
}

List<DomNode> _xpathStepCandidates(
  DomNode node,
  XPathStep step, {
  required bool includeSelf,
}) {
  List<DomNode> filter(Iterable<DomNode> source) => source
      .where((candidate) => matchesXPathTest(candidate, step.test))
      .toList(growable: false);

  switch (step.axis) {
    case XPathAxis.child:
      if (step.test == 'text()') {
        return node.children
            .where((child) => child.isText)
            .toList(growable: false);
      }
      if (step.test == 'node()') {
        return List<DomNode>.of(node.children, growable: false);
      }
      return filter(node.children);
    case XPathAxis.descendant:
      if (step.test == 'text()') {
        return domDescendants(
          node,
          includeSelf: false,
        ).where((candidate) => candidate.isText).toList(growable: false);
      }
      if (step.test == 'node()') {
        return domDescendants(node, includeSelf: false);
      }
      return filter(domDescendantElements(node, includeSelf: includeSelf));
    case XPathAxis.descendantOrSelf:
      if (step.test == 'text()') {
        return domDescendants(
          node,
          includeSelf: true,
        ).where((candidate) => candidate.isText).toList(growable: false);
      }
      if (step.test == 'node()') {
        return domDescendants(node, includeSelf: true);
      }
      final elements = domDescendantElements(node, includeSelf: true);
      return filter(elements);
    case XPathAxis.parent:
      final parent = node.parent;
      if (parent == null) return const <DomNode>[];
      return matchesXPathTest(parent, step.test)
          ? <DomNode>[parent]
          : const <DomNode>[];
    case XPathAxis.ancestor:
      final result = <DomNode>[];
      var current = node.parent;
      while (current != null) {
        if (matchesXPathTest(current, step.test)) result.add(current);
        current = current.parent;
      }
      return result;
    case XPathAxis.ancestorOrSelf:
      final result = <DomNode>[];
      DomNode? current = node;
      while (current != null) {
        if (matchesXPathTest(current, step.test)) result.add(current);
        current = current.parent;
      }
      return result;
    case XPathAxis.self:
      return matchesXPathTest(node, step.test)
          ? <DomNode>[node]
          : const <DomNode>[];
    case XPathAxis.followingSibling:
    case XPathAxis.precedingSibling:
      final parent = node.parent;
      if (parent == null) return const <DomNode>[];
      final siblings = parent.children;
      final index = siblings.indexOf(node);
      if (index < 0) return const <DomNode>[];
      final range = step.axis == XPathAxis.followingSibling
          ? siblings.sublist(index + 1)
          : siblings.sublist(0, index);
      final ordered = step.axis == XPathAxis.precedingSibling
          ? range.reversed
          : range;
      return filter(ordered);
    case XPathAxis.attribute:
      if (!node.isElement) return const <DomNode>[];
      if (step.test == '*') {
        return node.attributeNodes;
      }
      final attribute = node.attributeNode(step.test);
      return attribute == null ? const <DomNode>[] : <DomNode>[attribute];
    case XPathAxis.following:
    case XPathAxis.preceding:
      final all = domDescendantElements(node.root, includeSelf: true);
      final start = all.indexOf(node);
      if (start < 0) return const <DomNode>[];
      final following = all.where((candidate) {
        if (candidate == node) return false;
        if (!_isAfterInDocument(node, candidate)) return false;
        return node.followingOrPrecedingExcludesAncestor(
          candidate,
          following: true,
        );
      });
      final preceding = all.where((candidate) {
        if (candidate == node) return false;
        if (!_isAfterInDocument(candidate, node)) return false;
        return candidate.followingOrPrecedingExcludesAncestor(
          node,
          following: false,
        );
      });
      return filter(
        step.axis == XPathAxis.following
            ? following
            : preceding.toList().reversed,
      );
  }
}

bool _isAfterInDocument(DomNode earlier, DomNode later) {
  int indexOf(DomNode node) {
    final all = <DomNode>[];
    void visit(DomNode current) {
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

extension on DomNode {
  bool followingOrPrecedingExcludesAncestor(
    DomNode other, {
    required bool following,
  }) {
    var current = following ? other.parent : parent;
    while (current != null) {
      if (current == this) return false;
      current = current.parent;
    }
    return true;
  }
}

List<DomNode> _applyXPathPredicate(
  List<DomNode> candidates,
  XPathAst predicate,
  DomNode document,
) {
  final result = <DomNode>[];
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
  if (value is List<DomNode>) return value.isNotEmpty;
  if (value is DomNode) return true;
  return false;
}

Object? _evalXPathFunction(
  XPathFunctionAst function,
  _XPathEvalContext context,
) {
  Object? arg(int index) => index < function.args.length
      ? _evalXPathAst(function.args[index], context)
      : null;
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
    case 'concat':
      return List.generate(function.args.length, text).join();
    case 'substring':
      final start = _xpathNumberValue(arg(1));
      final length = function.args.length > 2
          ? _xpathNumberValue(arg(2))
          : double.infinity;
      if (!start.isFinite || length.isNaN || length <= 0) return '';
      final first = (start + 0.5).floor();
      final end = length.isInfinite ? length : first + (length + 0.5).floor();
      var i = 0;
      return String.fromCharCodes(
        text(0).runes.where((_) {
          i++;
          return i >= first && i < end;
        }),
      );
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
      return <DomNode>[context.node];
    case 'string':
      return function.args.isEmpty
          ? context.node.rawValue
          : _xpathStringValue(arg(0));
    case 'string-length':
      return text(0).length;
    case 'count':
      final value = arg(0);
      return value is List<DomNode> ? value.length : 0;
    case 'true':
      return true;
    case 'false':
      return false;
    case 'name':
    case 'local-name':
      final value = arg(0);
      DomNode? node;
      if (value is List<DomNode> && value.isNotEmpty) {
        node = value.first;
      } else if (value is DomNode) {
        node = value;
      } else if (function.args.isEmpty) {
        node = context.node;
      }
      if (node == null) return '';
      if (node.isAttribute) return node.name;
      return node.name;
    default:
      throw const SelectorSyntaxException();
  }
}

String _normalizeXPathSpace(String input) =>
    input.replaceAll('\u00A0', ' ').replaceAll(RegExp(r'\s+'), ' ').trim();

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
  if (value is DomNode) return value.rawValue;
  if (value is List<DomNode>) {
    return value.isEmpty ? '' : value.first.rawValue;
  }
  return '';
}

bool _xpathBoolValue(Object? value) {
  if (value is bool) return value;
  if (value is num) return value != 0;
  if (value is String) return value.isNotEmpty;
  if (value is DomNode) return true;
  if (value is List<DomNode>) return value.isNotEmpty;
  return false;
}

num _xpathNumberValue(Object? value) {
  if (value is num) return value;
  return num.tryParse(_xpathStringValue(value).trim()) ?? double.nan;
}

bool _xpathCompare(String operator, Object? left, Object? right) {
  if (left is List<DomNode> || right is List<DomNode>) {
    final leftNodes = left is List<DomNode>
        ? left
        : (left is DomNode ? <DomNode>[left] : null);
    final rightNodes = right is List<DomNode>
        ? right
        : (right is DomNode ? <DomNode>[right] : null);
    if (leftNodes != null && rightNodes != null) {
      for (final a in leftNodes) {
        for (final b in rightNodes) {
          if (_compareScalar(operator, a.rawValue, b.rawValue)) return true;
        }
      }
      return false;
    }
    if (leftNodes != null) {
      return leftNodes.any(
        (node) => _compareScalar(operator, node.rawValue, right),
      );
    }
    return rightNodes!.any(
      (node) => _compareScalar(operator, left, node.rawValue),
    );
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

bool _compareNumbers(String operator, num left, num right) =>
    switch (operator) {
      '=' => left == right,
      '!=' => left != right,
      '<' => left < right,
      '<=' => left <= right,
      '>' => left > right,
      '>=' => left >= right,
      _ => false,
    };
