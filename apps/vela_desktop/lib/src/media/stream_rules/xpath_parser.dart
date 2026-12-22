final class SelectorSyntaxException implements Exception {
  const SelectorSyntaxException([this.code = 'unsupported_selector']);
  final String code;
}

enum XPathAxis {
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

final class XPathStep {
  const XPathStep(this.axis, this.test, this.predicates);

  final XPathAxis axis;
  final String test;
  final List<XPathAst> predicates;
}

sealed class XPathAst {
  const XPathAst();
}

final class XPathFilterAst extends XPathAst {
  const XPathFilterAst(this.input, this.predicates, this.tail);
  final XPathAst input;
  final List<XPathAst> predicates;
  final XPathAst? tail;
}

final class XPathUnionAst extends XPathAst {
  const XPathUnionAst(this.branches);

  final List<XPathAst> branches;
}

final class XPathPathAst extends XPathAst {
  const XPathPathAst({
    required this.absolute,
    required this.descendantStart,
    required this.steps,
  });

  final bool absolute;
  final bool descendantStart;
  final List<XPathStep> steps;
}

final class XPathLiteralAst extends XPathAst {
  const XPathLiteralAst(this.value);

  final String value;
}

final class XPathNumberAst extends XPathAst {
  const XPathNumberAst(this.value);

  final num value;
}

final class XPathFunctionAst extends XPathAst {
  const XPathFunctionAst(this.name, this.args);

  final String name;
  final List<XPathAst> args;
}

final class XPathUnaryAst extends XPathAst {
  const XPathUnaryAst(this.operator, this.operand);

  final String operator;
  final XPathAst operand;
}

final class XPathBinaryAst extends XPathAst {
  const XPathBinaryAst(this.operator, this.left, this.right);

  final String operator;
  final XPathAst left;
  final XPathAst right;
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
      if (index >= length) throw const SelectorSyntaxException();
      tokens.add(
        _XPathToken(_XPathTokenKind.string, source.substring(start, index)),
      );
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
      tokens.add(
        _XPathToken(_XPathTokenKind.number, source.substring(start, index)),
      );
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
    if (code == 0x3a &&
        index + 1 < length &&
        source.codeUnitAt(index + 1) == 0x3a) {
      tokens.add(const _XPathToken(_XPathTokenKind.doubleColon, '::'));
      index += 2;
      continue;
    }
    if (code == 0x28 ||
        code == 0x29 ||
        code == 0x5b ||
        code == 0x5d ||
        code == 0x2c ||
        code == 0x7c ||
        code == 0x2b ||
        code == 0x2d ||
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
      throw const SelectorSyntaxException();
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
            throw const SelectorSyntaxException();
          }
          continue;
        }
        break;
      }
      tokens.add(
        _XPathToken(_XPathTokenKind.name, source.substring(start, index)),
      );
      continue;
    }
    throw const SelectorSyntaxException();
  }
  tokens.add(const _XPathToken(_XPathTokenKind.eof, ''));
  return tokens;
}

final class XPathParser {
  XPathParser(this.source) : _tokens = _tokenizeXPath(source);

  final String source;
  final List<_XPathToken> _tokens;
  int _index = 0;

  static const Set<String> _functions = <String>{
    'substring-before', 'substring-after', 'translate', 'ends-with',
    'number', 'boolean', 'floor', 'ceiling', 'round',
    'not',
    'starts-with',
    'contains',
    'normalize-space',
    'concat',
    'substring',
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

  XPathAst parse() {
    var depth = 0, unary = 0;
    for (final token in _tokens) {
      if (token.kind == _XPathTokenKind.lParen || token.kind == _XPathTokenKind.lBracket) {
        depth++;
      } else if (token.kind == _XPathTokenKind.rParen || token.kind == _XPathTokenKind.rBracket) {
        depth--;
      }
      unary = token.kind == _XPathTokenKind.minus || token.kind == _XPathTokenKind.plus
          ? unary + 1 : 0;
      if (depth > 32 || unary > 32) throw const SelectorSyntaxException('selector_depth_exceeded');
    }
    final expression = _parseUnion();
    final pending = <XPathAst>[expression];
    var nodes = 0, steps = 0;
    while (pending.isNotEmpty) {
      final ast = pending.removeLast();
      nodes++;
      switch (ast) {
        case XPathPathAst():
          nodes += ast.steps.length;
          steps += ast.steps.length;
          for (final step in ast.steps) {
            pending.addAll(step.predicates);
          }
        case XPathFunctionAst():
          pending.addAll(ast.args);
        case XPathBinaryAst():
          pending.addAll([ast.left, ast.right]);
        case XPathUnaryAst():
          pending.add(ast.operand);
        case XPathUnionAst():
          pending.addAll(ast.branches);
        case XPathFilterAst():
          pending.add(ast.input);
          pending.addAll(ast.predicates);
          if (ast.tail != null) pending.add(ast.tail!);
        default:
          break;
      }
      if (steps > 128 || nodes > 512) throw const SelectorSyntaxException('selector_budget_exceeded');
    }
    if (_current.kind != _XPathTokenKind.eof) {
      throw const SelectorSyntaxException();
    }
    return expression;
  }

  XPathAst _parseUnion() {
    var left = _parseOr();
    while (_current.kind == _XPathTokenKind.pipe) {
      _advance();
      final right = _parseOr();
      if (left is XPathUnionAst) {
        left = XPathUnionAst(<XPathAst>[...left.branches, right]);
      } else {
        left = XPathUnionAst(<XPathAst>[left, right]);
      }
    }
    return left;
  }

  XPathAst _parseOr() {
    var left = _parseAnd();
    while (_isName('or')) {
      _advance();
      left = XPathBinaryAst('or', left, _parseAnd());
    }
    return left;
  }

  XPathAst _parseAnd() {
    var left = _parseComparison();
    while (_isName('and')) {
      _advance();
      left = XPathBinaryAst('and', left, _parseComparison());
    }
    return left;
  }

  XPathAst _parseComparison() {
    var left = _parseAdditive();
    if (_current.kind == _XPathTokenKind.operator) {
      final operator = _advance().text;
      left = XPathBinaryAst(operator, left, _parseAdditive());
    }
    return left;
  }

  XPathAst _parseAdditive() {
    var left = _parseMultiplicative();
    while (_current.kind == _XPathTokenKind.plus ||
        _current.kind == _XPathTokenKind.minus) {
      final operator = _advance().text;
      left = XPathBinaryAst(operator, left, _parseMultiplicative());
    }
    return left;
  }

  XPathAst _parseMultiplicative() {
    var left = _parseUnary();
    while (_isName('div') || _isName('mod') || _isName('*')) {
      final operator = _advance().text.toLowerCase();
      left = XPathBinaryAst(operator, left, _parseUnary());
    }
    return left;
  }

  XPathAst _parseUnary() {
    if (_current.kind == _XPathTokenKind.minus ||
        _current.kind == _XPathTokenKind.plus) {
      final operator = _advance().text;
      return XPathUnaryAst(operator, _parseUnary());
    }
    return _parsePrimary();
  }

  XPathAst _parsePrimary() {
    final token = _current;
    if (token.kind == _XPathTokenKind.string) {
      _advance();
      return XPathLiteralAst(token.text);
    }
    if (token.kind == _XPathTokenKind.number) {
      _advance();
      final value = num.tryParse(token.text);
      if (value == null) throw const SelectorSyntaxException();
      return XPathNumberAst(value);
    }
    if (token.kind == _XPathTokenKind.lParen) {
      _advance();
      final inner = _parseUnion();
      if (_current.kind != _XPathTokenKind.rParen) {
        throw const SelectorSyntaxException();
      }
      _advance();
      final predicates = <XPathAst>[];
      while (_current.kind == _XPathTokenKind.lBracket) {
        _advance();
        predicates.add(_parseUnion());
        if (_current.kind != _XPathTokenKind.rBracket) {
          throw const SelectorSyntaxException();
        }
        _advance();
      }
      final tail =
          _current.kind == _XPathTokenKind.slash ||
              _current.kind == _XPathTokenKind.doubleSlash
          ? _parsePath()
          : null;
      return predicates.isEmpty && tail == null
          ? inner
          : XPathFilterAst(inner, predicates, tail);
    }
    if (token.kind == _XPathTokenKind.name &&
        _peek().kind == _XPathTokenKind.lParen) {
      return _parseFunctionCall();
    }
    if (_startsPath(token)) return _parsePath();
    throw const SelectorSyntaxException();
  }

  bool _startsPath(_XPathToken token) =>
      token.kind == _XPathTokenKind.slash ||
      token.kind == _XPathTokenKind.doubleSlash ||
      token.kind == _XPathTokenKind.dot ||
      token.kind == _XPathTokenKind.dotDot ||
      token.kind == _XPathTokenKind.at ||
      token.kind == _XPathTokenKind.name ||
      (token.kind == _XPathTokenKind.name && token.text == '*');

  XPathAst _parseFunctionCall() {
    final name = _advance().text.toLowerCase();
    if (!_functions.contains(name)) throw const SelectorSyntaxException();
    _advance(); // (
    final args = <XPathAst>[];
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
      throw const SelectorSyntaxException();
    }
    _advance();
    final (min, max) = switch (name) {
      'true' || 'false' || 'last' || 'position' || 'text' || 'node' => (0, 0),
      'number' || 'string' || 'string-length' || 'normalize-space' ||
          'name' || 'local-name' => (0, 1),
      'substring-before' || 'substring-after' || 'ends-with' ||
          'starts-with' || 'contains' => (2, 2),
      'substring' => (2, 3),
      'translate' => (3, 3),
      'concat' => (2, 512),
      _ => (1, 1),
    };
    if (args.length < min || args.length > max) throw const SelectorSyntaxException();
    return XPathFunctionAst(name, List.unmodifiable(args));
  }

  XPathAst _parsePath() {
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
        return const XPathPathAst(
          absolute: false,
          descendantStart: false,
          steps: <XPathStep>[],
        );
      }
    }

    final steps = <XPathStep>[];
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
        if (steps.isEmpty) throw const SelectorSyntaxException();
        break;
      }
      XPathAxis axis;
      String test;
      if (_current.kind == _XPathTokenKind.dot) {
        _advance();
        axis = XPathAxis.self;
        test = 'node()';
      } else if (_current.kind == _XPathTokenKind.dotDot) {
        _advance();
        axis = XPathAxis.parent;
        test = 'node()';
      } else if (_current.kind == _XPathTokenKind.at) {
        _advance();
        axis = XPathAxis.attribute;
        test = _parseAttributeTest();
      } else if (_current.kind == _XPathTokenKind.name &&
          _peek().kind == _XPathTokenKind.doubleColon) {
        axis = _parseAxis(_advance().text);
        _advance(); // ::
        test = _parseStepTest();
      } else {
        axis = XPathAxis.child;
        test = _parseStepTest();
      }
      if (pendingDescendant) {
        descendantStart = true;
        steps.add(const XPathStep(XPathAxis.descendantOrSelf, 'node()', []));
        pendingDescendant = false;
      }
      final predicates = <XPathAst>[];
      while (_current.kind == _XPathTokenKind.lBracket) {
        _advance();
        predicates.add(_parseUnion());
        if (_current.kind != _XPathTokenKind.rBracket) {
          throw const SelectorSyntaxException();
        }
        _advance();
      }
      steps.add(XPathStep(axis, test, List.unmodifiable(predicates)));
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
    return XPathPathAst(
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
        throw const SelectorSyntaxException();
      }
      return name;
    }
    throw const SelectorSyntaxException();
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
          throw const SelectorSyntaxException();
        }
        _advance();
        if (_current.kind != _XPathTokenKind.rParen) {
          throw const SelectorSyntaxException();
        }
        _advance();
        return '$name()';
      }
      final name = _advance().text;
      if (!RegExp(r'^[A-Za-z_][A-Za-z0-9_.:-]*$').hasMatch(name)) {
        throw const SelectorSyntaxException();
      }
      return name;
    }
    throw const SelectorSyntaxException();
  }

  XPathAxis _parseAxis(String raw) {
    switch (raw.toLowerCase()) {
      case 'child':
        return XPathAxis.child;
      case 'descendant':
        return XPathAxis.descendant;
      case 'descendant-or-self':
        return XPathAxis.descendantOrSelf;
      case 'parent':
        return XPathAxis.parent;
      case 'ancestor':
        return XPathAxis.ancestor;
      case 'ancestor-or-self':
        return XPathAxis.ancestorOrSelf;
      case 'self':
        return XPathAxis.self;
      case 'following-sibling':
        return XPathAxis.followingSibling;
      case 'preceding-sibling':
        return XPathAxis.precedingSibling;
      case 'attribute':
        return XPathAxis.attribute;
      case 'following':
        return XPathAxis.following;
      case 'preceding':
        return XPathAxis.preceding;
      default:
        throw const SelectorSyntaxException();
    }
  }
}
