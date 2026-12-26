import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_import.dart';

const _base = 'https://fixture.example.invalid';

CompiledStreamRule _rule({bool xpath = false}) {
  Map<String, Object?> stage(String path) => {
    'url': '$_base/$path',
    'list': xpath ? '//a[@class~="hit"]' : 'rows[]',
    if (!xpath) 'responseType': 'api',
    'fields': xpath
        ? {'name': './text()', 'url': './@href', 'id': './@data-id'}
        : {
            'name': '.name',
            'title': '.other',
            'url': '.link',
            'id': '.uid',
            'uid': '.other',
            'note': '.note',
          },
  };

  final entry = const StreamRuleImporter()
      .importPayload({
        'name': 'Offline fields',
        'baseUrl': _base,
        'search': stage('search?q={keyword}'),
        'chapter': stage('chapters{detailPath}'),
        'play': stage('play{chapterPath}'),
      })
      .entries
      .single;
  expect(entry.compiled, isNotNull, reason: entry.diagnostics.toString());
  return entry.compiled!;
}

StreamRuleTransportResponse _response(List<Map<String, Object?>> rows) =>
    StreamRuleTransportResponse(
      statusCode: 200,
      bodyText: jsonEncode({'rows': rows}),
    );

Matcher _throwsCode(String code) => throwsA(
  isA<StreamRuleFormatException>().having((error) => error.code, 'code', code),
);

void main() {
  const adapter = StreamRuleAdapter(maxExtractedText: 8);
  const link = '$_base/play.mp4';
  const good = {'name': 'A', 'link': link};

  test('conflicting aliases and optional values retain projection order', () {
    final rule = _rule();
    final response = _response([
      {
        'name': '  A\u00a0 \u0001 \t B  ',
        'link': link,
        'other': 'wrong',
        'uid': '  x  \u0002 y ',
        'note': ' n\t\tm ',
      },
      {...good, 'uid': ' \u0001 ', 'note': null},
      {...good, 'uid': '12345678', 'note': ''},
      good,
    ]);
    final hits = adapter.parseSearchResponse(rule, response);
    final chapters = adapter.parseChapterResponse(rule, response);
    final lines = adapter.parsePlayResponse(rule, response);
    for (final rows in [
      [
        for (final x in hits) [x.name, x.id, x.url, x.extra],
      ],
      [
        for (final x in chapters) [x.name, x.id, x.url, x.extra],
      ],
      [
        for (final x in lines) [x.name, x.id, x.url, x.extra],
      ],
    ]) {
      expect(rows, [
        [
          'A B',
          'x   y',
          Uri.parse(link),
          {'note': 'n\t\tm'},
        ],
        ['A', null, Uri.parse(link), <String, String>{}],
        ['A', '12345678', Uri.parse(link), <String, String>{}],
        ['A', null, Uri.parse(link), <String, String>{}],
      ]);
    }
    expect(() => hits.first.extra['note'] = 'edit', throwsUnsupportedError);
    expect(chapters.map((item) => item.episodeIndex), [0, 1, 2, 3]);
    expect(
      adapter.buildSearchRequest(rule, keyword: 'a & b').uri.queryParameters,
      {'q': 'a & b'},
    );
  });

  for (final (row, code) in <(Map<String, Object?>, String)>[
    ({'name': null, 'link': link}, 'missing_field'),
    ({'name': ' \t ', 'uid': '123456789'}, 'missing_field'),
    ({'name': '123456789', 'link': null}, 'text_too_long'),
    ({'name': 'ok', 'uid': '123456789'}, 'missing_field'),
    ({...good, 'uid': '123456789'}, 'text_too_long'),
    ({...good, 'note': '123456789'}, 'text_too_long'),
  ]) {
    test('chapter and play retain first error $code for $row', () {
      final rule = _rule();
      final response = _response([row]);
      expect(
        () => adapter.parseChapterResponse(rule, response),
        _throwsCode(code),
      );
      expect(
        () => adapter.parsePlayResponse(rule, response),
        _throwsCode(code),
      );
    });
  }

  test('search skips invalid rows and classifies the first failed field', () {
    final rule = _rule();
    var reported = 0;
    final items = adapter.parseSearchResponse(
      rule,
      _response([
        {'name': null},
        {'name': 'A', 'link': ''},
        {...good, 'uid': '123456789'},
        good,
      ]),
      onStats: (stats) {
        reported++;
        expect(stats, (nodes: 4, missingName: 1, missingLink: 1, unsafe: 1));
      },
    );
    expect(reported, 1);
    expect(items.single.name, 'A');
  });

  test(
    'XPath token predicate and warning order keep valid chapter ordinals',
    () {
      final rule = _rule(xpath: true);
      final codes = <String>[];
      final chapters =
          StreamRuleAdapter(onDiagnostic: (issue) => codes.add(issue.code))
              .parseChapterResponse(
                rule,
                const StreamRuleTransportResponse(
                  statusCode: 200,
                  bodyText:
                      '<root>'
                      '<a class="hit selected" href="/1" data-id="X">First</a>'
                      '<a class="hit">No link</a>'
                      '<a class="unhit" href="/ignored">Not selected</a>'
                      '<a class="hit" href="/3">Second</a>'
                      '</root>',
                ),
              );
      expect(codes, ['missing_field']);
      expect(
        [for (final x in chapters) (x.name, x.id, x.episodeIndex)],
        [('First', 'X', 0), ('Second', null, 1)],
      );
    },
  );

  test('invalid JSON is propagated for a compiled play stage', () {
    final rule = _rule();
    expect(
      () => adapter.parsePlayResponse(
        rule,
        const StreamRuleTransportResponse(statusCode: 200, bodyText: '{'),
      ),
      _throwsCode('invalid_json'),
    );
  });
}
