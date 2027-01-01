import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'stream_k1_v112_test.dart' show rule, imported;
import 'package:vela_desktop/src/media/stream_rules/selectors.dart';
import 'package:vela_desktop/src/media/stream_rules/dom.dart';
import 'package:vela_desktop/src/media/stream_rules/xpath_parser.dart' show SelectorSyntaxException;

void main() {
  test('P1-11 combined XPath recursion', () {
    for (final path in ["${'-' * 20}(${'-' * 20}1)", "${'number(' * 20}${'-' * 20}1${')' * 20}"]) {
      expect(() => parseFieldPlan(path, StreamRuleResponseFormat.xpath), throwsA(isA<SelectorSyntaxException>()));
    }
    parseFieldPlan("${'-' * 15}(${'-' * 16}1)", StreamRuleResponseFormat.xpath);
  });
  test('P2-01 translate charges UTF-16 expansion', () {
    final root = DomNode.document()..addChild(DomNode.element('a', {})..addChild(DomNode.text('a' * 60000)));
    expect(() => ExtractionDocument.dom(root).selectRootValue(
        parseFieldPlan("translate(//a,'a','😀')", StreamRuleResponseFormat.xpath)), throwsFormatException);
  });
  final data = {'rows': [{'id': 1, 'k': 'v'}, {'id': 2}, {'id': 3}]};
  plan(String path) => parseFieldPlan(path, StreamRuleResponseFormat.api);
  test('global bounded paths, negative offsets, slices and literal equality', () {
    final doc = ExtractionDocument.json(data);
    values(String path) => doc.selectList(plan(path));
    expect(values(r'$..id'), [1, 2, 3]);
    expect(values('rows[-1].id'), [3]);
    expect(values('rows[-4]'), isEmpty);
    expect(values('rows[0:3:2].id'), [1, 3]);
    expect(values('rows[::-1].id'), [3, 2, 1]);
    expect(values("rows[?(@.k=='v')].id"), [1]);
    expect(values(r'$..*'), isNotEmpty);
    for (final bad in ['rows[-]', 'rows[0x1]', 'rows[1:2:0]', 'rows[a:2]',
      'rows[9999999999999999999999]', 'rows[?(@.id==fn())]', 'rows[?(@.id=~/x/)]',
      'a..b..c..d', 'a.b${'.c' * 63}', 'a' * 513]) {
      expect(imported(rule({'url': '/p', 'urlPath': bad})).compiled, isNull, reason: bad);
    }
  });
  test('ordered fallback validates all branches and redacts diagnostics', () {
    entry(List<String> paths) => imported(rule({'url': '/p', 'urlPath': paths}));
    final stage = entry(['missing', 'rows[-1].id']).compiled!.stages[StreamRuleStageKind.play]!;
    expect(ExtractionDocument.json(data).selectField(stage.fieldPlans['url']!, null), '3');
    expect(entry(List.filled(5, 'a')).compiled, isNull);
    final diag = entry(['rows', 'privateValue()']).diagnostics.first;
    expect(diag.field, 'play.urlPath');
    expect(diag.stage, StreamRuleStageKind.play);
    expect(diag.toJson().toString(), isNot(contains('privateValue')));
  });
  test('result, per-expression and response limits fail before fallback', () {
    final rows = List.filled(18000, {'id': 3});
    final doc = ExtractionDocument.json({'rows': rows, 'ok': 1});
    final budget = throwsA(isA<StreamRuleFormatException>().having(
      (e) => e.code, 'code', 'selector_budget_exceeded'));
    expect(() => ExtractionDocument.json(List.filled(20001, 1)).selectList(plan(r'$[*]')), budget);
    final stage = imported(rule({'url': '/p', 'urlPath': [r'$..*', 'ok']}))
        .compiled!.stages[StreamRuleStageKind.play]!;
    expect(() => doc.selectField(stage.fieldPlans['url']!, null), budget);
    expect(() {
      for (var i = 0; i < 32; i++) {
        doc.selectList(plan('rows[*]'));
      }
    }, budget);
  });
  test('XPath arity, precedence, rounding and Unicode', () {
    final doc = ExtractionDocument.dom(DomNode.document());
    xpath(String path) => parseFieldPlan(path, StreamRuleResponseFormat.xpath);
    for (final e in {
      "substring-before('abc','b')": 'a', "substring-after('abc','b')": 'c',
      "translate('😀😃','😀','z')": 'z😃', "ends-with('a','a')": true,
      "number('2')": 2, 'boolean(0)': false, 'floor(2.9)': 2, 'ceiling(1.1)': 2,
      'round(-1.5)': -1, '2 + 12 div 3 div 2': 4, '-5 mod 2': -1,
    }.entries) {
      expect(doc.selectRootValue(xpath(e.key)), e.value, reason: e.key);
    }
    for (final bad in ['round()', 'number(1,2)', 'translate(1,2)', 'floor(1,2)',
      'boolean()', '${'(' * 33}1${')' * 33}', '/a' * 129]) {
      expect(() => xpath(bad), throwsA(anything), reason: bad);
    }
    expect(() => doc.selectField(xpath('1 div 0'), null), throwsFormatException);
  });

  test('budget debits before operations and reports only the allowlisted field', () {
    final budget = SelectorBudget(maxSteps: 2, maxResults: 1);
    budget.consume(2);
    expect(() => budget.consume(), throwsFormatException);
    expect(() => budget.checkResults(2), throwsFormatException);
    final diagnostics = <StreamRuleDiagnostic>[];
    final doc = ExtractionDocument.json(List.filled(20001, 1), onDiagnostic: diagnostics.add);
    final selector = parseFieldPlan(r'$[*]', StreamRuleResponseFormat.api,
        stage: StreamRuleStageKind.chapter, field: 'chapter.episodeUrlPath');
    expect(() => doc.selectRootValue(selector), throwsFormatException);
    expect(diagnostics.single.field, 'chapter.episodeUrlPath');
    expect(diagnostics.single.toJson().toString(), isNot(contains(r'$[*]')));
    const bad = StreamRuleDiagnostic(code: 'unsupported_selector', message: '',
        stage: StreamRuleStageKind.search, field: 'search.https://example.invalid');
    expect(bad.field, isNull);
    final deep = imported(rule({'url': '/p', 'urlPath': 'a${'[' * 17}0${']' * 17}'}));
    expect(deep.diagnostics.first.code, 'selector_depth_exceeded');
  });

  test('XPath node comparisons and constructed strings have bounded cost', () {
    final root = DomNode.document();
    for (var i = 0; i < 420; i++) {
      root.addChild(DomNode.element('a', {})..addChild(DomNode.text('a')));
      root.addChild(DomNode.element('b', {})..addChild(DomNode.text('b')));
    }
    final doc = ExtractionDocument.dom(root);
    expect(() => doc.selectRootValue(parseFieldPlan('//a = //b', StreamRuleResponseFormat.xpath)),
        throwsFormatException);
    final huge = DomNode.document()..addChild(DomNode.text('x' * 100001));
    expect(() => ExtractionDocument.dom(huge).selectRootValue(
        parseFieldPlan('string()', StreamRuleResponseFormat.xpath)), throwsFormatException);
  });
}
