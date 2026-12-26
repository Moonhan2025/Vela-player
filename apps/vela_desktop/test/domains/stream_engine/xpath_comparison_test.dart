import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rules/dom.dart';
import 'package:vela_desktop/src/media/stream_rules/xpath_evaluator.dart';
import 'package:vela_desktop/src/media/stream_rules/xpath_parser.dart';

import '../../stream_k1_v112_test.dart' show imported, rule;

void main() {
  const operators = ['*=', '~=', '^=', r'$='];
  const response = StreamRuleTransportResponse(
    statusCode: 200,
    bodyText:
        '<article class="row" id="row" title="row" data-id="row" '
        'role="row" name="row"><a href="/a">A</a></article>'
        '<article class="arrow"><a href="/b">B</a></article>',
  );
  for (final attr in ['class', 'id', 'title', 'data-id', 'role', 'name']) {
    for (final op in operators) {
      final predicate = '@$attr$op"row"';
      test('K1 search $predicate', () {
        final entry = imported({
          ...rule(),
          'searchList': '//article[$predicate]',
        });
        expect(entry.compiled, isNotNull, reason: entry.diagnostics.toString());
        final hits = const StreamRuleAdapter().parseSearchResponse(
          entry.compiled!,
          response,
        );
        final both = attr == 'class' && (op == '*=' || op == r'$=');
        expect(hits.map((hit) => hit.name).join(), both ? 'AB' : 'A');
      });
    }
  }

  final root =
      DomNode.element('root', {'id': 'x', 'div': 'x', 'literal': r'$=*='})
        ..addChild(
          DomNode.element('a', {'href': '/a'})..addChild(DomNode.text('x')),
        )
        ..addChild(DomNode.element('a', {})..addChild(DomNode.text('row')))
        ..addChild(DomNode.element('b', {})..addChild(DomNode.text('no')))
        ..addChild(DomNode.element('b', {})..addChild(DomNode.text('row')));
  Object? evaluate(String source) =>
      XPathExpression.parse(source).evaluateValue(root);
  for (final op in operators) {
    test('$op scalar and node-set comparisons', () {
      for (final (lhs, rhs, expected) in [
        ('@id', '""', false),
        ('@absent', '"x"', false),
        ('"x"', '@absent', false),
        ('@id', '"X"', false),
        ('42', '"42"', true),
        ('"42"', '42', true),
        ('true()', '"true"', true),
        ('"false"', 'false()', true),
        ('a', 'b', true),
        ('"row"', 'b', true),
        ('a', '"row"', true),
      ]) {
        expect(evaluate('$lhs$op$rhs'), expected, reason: '$lhs$op$rhs');
      }
    });
  }
  for (final expression in [
    '@*="x"',
    'child::*="x"',
    '*="x"',
    './*="x"',
    './/*="x"',
    '(*="x")',
    'true() and *="x"',
    'false() or *="x"',
    'contains("true", *="x")',
    '@div*="x"',
    '@**="x"',
    r'@literal="$=*="',
  ]) {
    test(
      'operand context $expression',
      () => expect(evaluate(expression), true),
    );
  }
  test('wildcard predicates and multiplication', () {
    expect(evaluate('*[@href="/a"]'), [root.children.first]);
    expect(evaluate('*[position()*2=4]'), [root.children[1]]);
    expect(evaluate('a[*="x"]'), isEmpty);
  });
  test('ASCII words only', () {
    for (final space in ['\t', '\n', '\f', '\r', ' ']) {
      expect(evaluate('"a${space}row${space}b"~="row"'), true);
      expect(evaluate('"a${space}row"~="a${space}row"'), false);
    }
    expect(evaluate('"a\u00a0row"~="row"'), false);
  });
  test('reject malformed comparisons', () {
    for (final source in [
      r'@id$',
      r'@id$ "x"',
      r'@id$=="x"',
      '@id*=^="x"',
      '@id="x"="x"',
    ]) {
      expect(
        () => XPathExpression.parse(source),
        throwsA(isA<SelectorSyntaxException>()),
        reason: source,
      );
    }
  });
  test('AST step and node limits', () {
    XPathExpression.parse('/a' * 128);
    XPathExpression.parse('-1${'+1' * 255}');
    for (final source in ['/a' * 129, '1${'+1' * 256}']) {
      expect(
        () => XPathExpression.parse(source),
        throwsA(
          isA<SelectorSyntaxException>().having(
            (e) => e.code,
            'code',
            'selector_budget_exceeded',
          ),
        ),
      );
    }
  });
  test(
    'word iteration consumes parent budget even within string length allowance',
    () {
      final budget = SelectorBudget(
        maxSteps: 1000,
        maxResults: 10,
        parent: SelectorBudget(maxSteps: 230, maxResults: 10),
      );
      expect(
        () =>
            XPathExpression.parse('"${'a ' * 100}"~="z"')
                .evaluateValue(root, budget: budget),
        throwsA(
          isA<StreamRuleFormatException>().having(
            (e) => e.code,
            'code',
            'selector_budget_exceeded',
          ),
        ),
      );
    },
  );
  test('large response exceeds field budget', () {
    final node = DomNode.element('a', {'class': 'a ' * 51000});
    for (final op in operators) {
      expect(
        () => XPathExpression.parse('@class$op"z"').evaluateValue(node),
        throwsA(
          isA<StreamRuleFormatException>().having(
            (e) => e.code,
            'code',
            'selector_budget_exceeded',
          ),
        ),
      );
    }
  });
}
