import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rules/templates.dart';

import '../../stream_k1_v112_test.dart'
    show imported, origin, rule, Http, Sniffer, run;

void main() {
  const adapter = StreamRuleAdapter();
  test('expanded play headers trust only the rule origin', () {
    const api = 'https://other.invalid';
    final compiled = imported(
      rule({
        'url': '$api/play',
        'urlPath': 'media',
        'headers': {'Referer': '{baseUrl}/watch/@vid', 'X-Video': '@source'},
      }),
    ).compiled!;
    StreamRuleTransportRequest build({
      String vid = '42',
      String base = origin,
      String source = 'client',
    }) => adapter.buildRequest(compiled, StreamRuleStageKind.play, {
      'baseUrl': base,
      'vid': vid,
      'source': source,
    });
    final valid = build();
    expect(valid.uri.origin, api);
    expect(valid.headers['Referer'], '$origin/watch/42');
    expect(valid.headers['X-Video'], 'client');
    final rejected = throwsA(
      isA<StreamRuleFormatException>().having(
        (e) => e.code,
        'code',
        'invalid_header',
      ),
    );
    expect(() => build(base: api), rejected);
    expect(() => build(vid: '{vid}'), rejected);
    expect(() => build(source: 'token'), rejected);
    expect(() => build(source: '%250A'), rejected);
  });
  const variables = {
    'keyword': 'a b',
    'source': 's',
    'episodeIndex': '2',
    'episodeNumber': '3',
    'roadIndex': '0',
    'roadNumber': '1',
    'example': 'changed',
  };
  for (final mail in [
    'user@example.com',
    'a-b@example.com',
    'first-last@example.com',
    'first-@example.com',
    'foo+bar@example.com',
    'user@keyword.com',
    'first.last-@sub.example.com',
    'first-@keyword.com',
  ]) {
    test('literal $mail across request formats', () {
      expect(substituteRaw(mail, variables), mail);
      expect(substituteUrl('/$mail', variables), '/$mail');
      expect(substituteBody({'to': mail}, variables), {'to': mail});
      expect(substituteFormString('to=$mail', variables), 'to=$mail');
    });
  }
  for (final (template, expected) in [
    ('-@episodeNumber-@roadNumber', '-3-1'),
    ('@source-@episodeNumber-@roadNumber.html', 's-3-1.html'),
    ('@episodeIndex-@roadIndex', '2-0'),
    ('first-{keyword}.com', 'first-a b.com'),
    ('@keyword/{keyword}/{{ keyword }}', 'a b/a b/a b'),
    ('first-@example.com @keyword', 'first-@example.com a b'),
  ]) {
    test(
      'expand $template',
      () => expect(substituteRaw(template, variables), expected),
    );
  }
  test('search URL preserves mail and expands query keyword', () {
    final entry = imported({
      ...rule(),
      'searchURL': '/find?q=@keyword&to=first-@example.com&cc=user@keyword.com',
    });
    expect(entry.compiled, isNotNull, reason: entry.diagnostics.toString());
    expect(
      adapter
          .buildSearchRequest(entry.compiled!, keyword: 'a b')
          .uri
          .queryParameters,
      {'q': 'a b', 'to': 'first-@example.com', 'cc': 'user@keyword.com'},
    );
  });
  test('unknown variables fail compilation and expansion', () {
    final entry = imported({
      ...rule(),
      'searchURL': '/find?q=@keyword-@unknown',
    });
    expect(entry.compiled, isNull);
    expect(
      entry.diagnostics.map((d) => d.code),
      contains('missing_template_variable'),
    );
    expect(
      () => substituteRaw('x-@unknown', variables),
      throwsA(
        isA<StreamRuleFormatException>().having(
          (e) => e.code,
          'code',
          'missing_template_variable',
        ),
      ),
    );
  });
  test(
    'later API request uses extracted variable in URL, query, header and JSON',
    () async {
      const template = 'first-@example.com-@clip';
      final http = Http([
        {'id': 'abc', 'next': 'next'},
        {'media': 'movie.mp4'},
      ]);
      await run(
        rule({
          'steps': [
            {
              'url': '/start',
              'urlPath': 'next',
              'extract': {'clip': 'id'},
            },
            {
              'request': {
                'url': '/play/-@clip',
                'method': 'POST',
                'query': {'q': template},
                'headers': {'X-Number': template},
                'body': {'value': template},
              },
              'playUrlPath': 'media',
            },
          ],
        }),
        http,
        Sniffer(),
      );
      expect(http.calls, hasLength(2));
      final request = http.calls.last;
      const expected = 'first-@example.com-abc';
      expect(request.uri.path, '/play/-abc');
      expect(request.uri.queryParameters['q'], expected);
      expect(request.headers['X-Number'], expected);
      expect(request.body, {'value': expected});
    },
  );
}
