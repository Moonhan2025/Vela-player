import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_import.dart';

const _baseUrl = 'https://alpha.example.test';
const _otherBaseUrl = 'https://beta.example.test';

Map<String, Object?> _baseRule({
  String name = 'Fixture Rule',
  String baseUrl = _baseUrl,
}) =>
    <String, Object?>{
      'name': name,
      'baseUrl': baseUrl,
      'description': 'local fixture',
      'search': <String, Object?>{
        'url': '$baseUrl/search?q={keyword}',
        'list': "//li[@class='hit']",
        'name': ".//span[@class='name']/text()",
        'result': ".//a/@href",
        'cover': ".//img/@data-src",
        'description': ".//p[@class='desc']/text()",
      },
      'detail': <String, Object?>{
        'url': '$baseUrl/detail{detailPath}',
        'name': "//h1/text()",
        'cover': "//img[@id='poster']/@src",
        'description': "//div[@id='summary']/text()",
      },
      'chapter': <String, Object?>{
        'url': '$baseUrl/chapters{detailPath}',
        'list': "//ul[@id='chapters']/li",
        'name': ".//a/text()",
        'result': ".//a/@href",
      },
      'play': <String, Object?>{
        'url': '$baseUrl/play{chapterPath}',
        'list': '//source',
        'name': './@label',
        'result': './@src',
      },
    };

Map<String, Object?> _copyRule(Map<String, Object?> source) =>
    (jsonDecode(jsonEncode(source)) as Map<Object?, Object?>)
        .cast<String, Object?>();

Matcher _throwsRuleCode(String code) => throwsA(
      predicate(
        (Object? error) =>
            error is StreamRuleFormatException && error.code == code,
        'StreamRuleFormatException($code)',
      ),
    );

List<String> _diagnosticCodes(StreamRuleImportEntry entry) =>
    entry.diagnostics.map((diagnostic) => diagnostic.code).toList();

const _k1Base = 'https://example.org/';
const _k1Word = '星 海&+';

Map<String, Object?> _k1Rule(int i, {String? baseURL}) {
  final base = baseURL ?? _k1Base;
  final rule = <String, Object?>{
    'name': 'S$i',
    'version': '1',
    'api': '10',
    'type': 'anime',
    'baseURL': base,
    'muliSources': true,
    'useWebview': i == 4,
    'useNativePlayer': true,
    'searchURL': '${base}find?q=@keyword',
    'searchList': '//article',
    'searchName': '//a',
    'searchResult': '//a',
    'chapterRoads': '//section',
    'chapterResult': '//a',
    'userAgent': '',
  };
  if (i > 1) {
    rule['searchMode'] = i > 2 ? 'api' : 'xpath';
    rule['chapterMode'] = i > 3 ? 'api' : 'xpath';
  }
  if (i > 2) {
    rule['searchApiConfig'] = <String, Object?>{
      'request': <String, Object?>{
        'method': i == 5 ? 'POST' : 'GET',
        'url': '${base}find',
        ...(i == 5
            ? <String, Object?>{
                'bodyType': 'json',
                'body': <String, Object?>{'keyword': '@keyword'},
              }
            : <String, Object?>{
                'query': <String, Object?>{'q': '@keyword'},
              }),
      },
      'listPath': r'$.list[*]',
      'namePath': r'$.name',
      'sourcePath': r'$.id',
      'sourceTemplate': i == 3 ? '${base}detail/@source' : '',
    };
  }
  if (i > 3) {
    rule['chapterApiConfig'] = <String, Object?>{
      'request': <String, Object?>{
        'method': 'GET',
        'url': '${base}detail/@source',
      },
      'episodePage': <String, Object?>{
        'url': '${base}play/@source/@roadNumber/@episodeUrl',
        'query': <String, Object?>{},
      },
      ...(i == 4
          ? <String, Object?>{
              'format': 'delimited',
              'roadNamesPath': r'$.data.vod_play_from',
              'roadEpisodesPath': r'$.data.vod_play_url',
              'roadSeparator': r'$$$',
              'episodeSeparator': '#',
              'fieldSeparator': r'$',
            }
          : <String, Object?>{
              'format': 'nested',
              'roadsPath': r'$.roads[*]',
              'roadNamePath': r'$.name',
              'episodesPath': r'$.eps[*]',
              'episodeNamePath': r'$.num',
              'episodeUrlPath': r'$.key',
            }),
    };
  }
  return rule;
}

void main() {
  const importer = StreamRuleImporter();
  const adapter = StreamRuleAdapter();

  group('import and classification', () {
    test('imports one XPath rule with stable id, version, and unknown fields',
        () {
      final raw = _baseRule()
        ..['author'] = 'fixture-author'
        ..['customMeta'] = <String, Object?>{
          'region': 'fixture',
          'flags': <String>['one', 'two'],
        };

      final batch = importer.importPayload(raw);
      expect(batch.entries, hasLength(1));
      final entry = batch.entries.single;
      expect(entry.disposition, StreamRuleImportDisposition.added);
      expect(entry.rule, isNotNull);
      expect(entry.compiled, isNotNull);
      expect(entry.preview, isNotNull);
      expect(entry.preview!.compatible, isTrue);
      expect(entry.preview!.enabled, isFalse);
      expect(entry.preview!.playReady, isTrue);
      expect(entry.preview!.livePlayable, isFalse);

      final rule = entry.rule!;
      expect(rule.id, startsWith('rule_'));
      expect(rule.version, isNotEmpty);
      expect(rule.baseUrl, _baseUrl);
      expect(rule.payload['customMeta'], <String, Object?>{
        'region': 'fixture',
        'flags': <String>['one', 'two'],
      });
      expect(rule.extensions['customMeta'], rule.payload['customMeta']);
      expect(rule.author, 'fixture-author');

      final second = importer.importPayload(raw).entries.single.rule!;
      expect(second.id, rule.id);
      expect(second.version, rule.version);
      expect(batch.persistedRules.map((item) => item.id), <String>[rule.id]);
    });

    test('uses name and baseUrl for stable id and content hash for version', () {
      final first = importer.importPayload(_baseRule()).entries.single.rule!;
      final changedBody = _baseRule();
      (changedBody['search']! as Map<String, Object?>)['list'] =
          '//li[@class="changed"]';
      final second =
          importer.importPayload(changedBody).entries.single.rule!;
      expect(second.id, first.id);
      expect(second.version, isNot(first.version));

      final renamed = _baseRule(name: 'Renamed Fixture');
      final third = importer.importPayload(renamed).entries.single.rule!;
      expect(third.id, isNot(first.id));
    });

    test('keeps enabled, compatible, and playable states distinct', () {
      final enabledRule = _baseRule()..['enabled'] = true;
      final entry = importer.importPayload(enabledRule).entries.single;
      expect(entry.disposition, StreamRuleImportDisposition.added);
      expect(entry.preview!.enabled, isTrue);
      expect(entry.preview!.compatible, isTrue);
      expect(entry.preview!.playReady, isTrue);
      expect(entry.preview!.livePlayable, isFalse);

      final noPlay = _baseRule()..remove('play');
      final noPlayEntry = importer.importPayload(noPlay).entries.single;
      expect(noPlayEntry.disposition, StreamRuleImportDisposition.added);
      expect(noPlayEntry.preview!.compatible, isTrue);
      expect(noPlayEntry.preview!.playReady, isFalse);
      expect(noPlayEntry.preview!.livePlayable, isFalse);
    });

    test('handles arrays, duplicates, conflicts, invalid items, and existing',
        () {
      final original = _baseRule();
      final conflict = _baseRule();
      (conflict['search']! as Map<String, Object?>)['list'] =
          '//li[@class="conflict"]';
      final existing = importer.importPayload(original).entries.single.rule!;

      final batch = importer.importPayload(<Object?>[
        original,
        original,
        conflict,
        'not-a-rule',
      ], existing: <Object?>[existing]);

      expect(batch.entries, hasLength(4));
      expect(batch.entries[0].disposition, StreamRuleImportDisposition.duplicate);
      expect(batch.entries[1].disposition, StreamRuleImportDisposition.duplicate);
      expect(batch.entries[2].disposition, StreamRuleImportDisposition.conflict);
      expect(batch.entries[3].disposition, StreamRuleImportDisposition.invalid);
      expect(batch.persistedRules, isEmpty);
    });

    test('imports a multi-file batch with source indexes and json text', () {
      final alpha = _baseRule();
      final beta = _baseRule(baseUrl: _otherBaseUrl, name: 'Beta Fixture');
      final batch = importer.importFiles(<Object?>[
        jsonEncode(alpha),
        <Object?>[beta, alpha],
        jsonEncode(beta),
        '{broken',
      ]);

      expect(batch.entries, hasLength(5));
      expect(batch.entries[0].disposition, StreamRuleImportDisposition.added);
      expect(batch.entries[0].sourceIndex, 0);
      expect(batch.entries[1].disposition, StreamRuleImportDisposition.added);
      expect(batch.entries[1].sourceIndex, 1);
      expect(batch.entries[2].disposition, StreamRuleImportDisposition.duplicate);
      expect(batch.entries[2].sourceIndex, 1);
      expect(batch.entries[3].disposition, StreamRuleImportDisposition.duplicate);
      expect(batch.entries[3].sourceIndex, 2);
      expect(batch.entries[4].disposition, StreamRuleImportDisposition.invalid);
      expect(batch.entries[4].sourceIndex, 3);
      expect(_diagnosticCodes(batch.entries[4]), contains('invalid_json'));
      expect(batch.persistedRules, hasLength(2));
    });

    test('reports unsupported formats and expressions without persistence', () {
      final unsupportedFormat = _baseRule()
        ..['search'] = <String, Object?>{
          'url': '$_baseUrl/api',
          'responseType': 'graphql',
          'list': 'data.items',
          'fields': <String, Object?>{'name': 'name', 'url': 'url'},
        };
      final unsupportedXPath = _baseRule()
        ..['search'] = <String, Object?>{
          'url': '$_baseUrl/search?q={keyword}',
          'list': "//li[document('x')]",
          'name': './/span/text()',
          'result': './/a/@href',
        };
      final batch = importer.importPayload(
        <Object?>[unsupportedFormat, unsupportedXPath],
      );

      expect(batch.entries, hasLength(2));
      expect(batch.entries[0].disposition, StreamRuleImportDisposition.unsupported);
      expect(_diagnosticCodes(batch.entries[0]),
          contains('unsupported_response_format'));
      expect(batch.entries[1].disposition, StreamRuleImportDisposition.unsupported);
      expect(_diagnosticCodes(batch.entries[1]), contains('unsupported_selector'));
      expect(batch.persistedRules, isEmpty);
    });
  });

  group('secret and execution field rejection', () {
    test('rejects secret headers and never leaks secret values', () {
      const secret = 'fixture-secret-token-value-12345';
      final raw = _baseRule();
      (raw['search']! as Map<String, Object?>)['headers'] =
          <String, Object?>{'Authorization': 'Bearer $secret'};

      final batch = importer.importPayload(raw);
      final entry = batch.entries.single;
      expect(entry.disposition, StreamRuleImportDisposition.invalid);
      expect(entry.rule, isNull);
      expect(entry.preview, isNull);
      expect(batch.persistedRules, isEmpty);
      expect(_diagnosticCodes(entry), contains('secret_field'));
      final rendered = <String>[
        jsonEncode(entry.toJson()),
        entry.toString(),
        ...entry.diagnostics.map((item) => '${item.code} ${item.message}'),
      ].join('\n');
      expect(rendered.contains(secret), isFalse);
    });

    test('rejects dangerous execution fields and dangerous string values', () {
      final scriptRule = _baseRule()..['eval'] = 'run()';
      final dangerousUrl = _baseRule();
      (dangerousUrl['search']! as Map<String, Object?>)['url'] =
          'javascript:alert(1)';
      final batch = importer.importPayload(<Object?>[scriptRule, dangerousUrl]);

      expect(batch.entries[0].disposition, StreamRuleImportDisposition.invalid);
      expect(batch.entries[1].disposition, StreamRuleImportDisposition.invalid);
      expect(_diagnosticCodes(batch.entries[0]), contains('dangerous_field'));
      expect(_diagnosticCodes(batch.entries[1]), contains('dangerous_value'));
      expect(batch.persistedRules, isEmpty);
    });

    test('preview contains only safe summary fields', () {
      final raw = _baseRule();
      (raw['search']! as Map<String, Object?>)['headers'] =
          <String, Object?>{'Accept': 'application/xml'};
      (raw['play']! as Map<String, Object?>)['method'] = 'GET';

      final entry = importer.importPayload(raw).entries.single;
      expect(entry.disposition, StreamRuleImportDisposition.added);
      final previewJson = jsonEncode(entry.preview!.toJson());
      expect(previewJson.contains('Accept'), isFalse);
      expect(previewJson.contains('/search'), isFalse);
      expect(previewJson.contains('//li'), isFalse);
      expect(previewJson.contains('source'), isFalse);
      expect(entry.preview!.toJson().keys.toList(), <String>[
        'id',
        'version',
        'name',
        'compatible',
        'enabled',
        'playReady',
        'livePlayable',
        'requiresWebview',
        'stages',
      ]);
    });
  });

  group('declarative mode compilation and staged transport interface', () {
    test('compiles default XPath, XPath/XPath, API/XPath, and API/API', () {
      final defaultRule = _baseRule()..['id'] = 'mode-default';
      final explicitXPath = _copyRule(_baseRule())
        ..['id'] = 'mode-xpath-xpath'
        ..['search'] = <String, Object?>{
          'url': '$_baseUrl/search?q={keyword}',
          'requestType': 'xpath',
          'responseType': 'xpath',
          'list': "//li[@class='hit']",
          'name': ".//span[@class='name']/text()",
          'result': ".//a/@href",
        };
      final apiXPath = _copyRule(_baseRule())
        ..['id'] = 'mode-api-xpath'
        ..['search'] = <String, Object?>{
          'url': '$_baseUrl/api/search',
          'requestType': 'api',
          'responseType': 'xpath',
          'method': 'POST',
          'data': <String, Object?>{
            'keywords': '{{keyword}}',
          },
          'list': '//item',
          'name': './/title/text()',
          'result': './/link/text()',
        };
      final apiApi = _copyRule(_baseRule())
        ..['id'] = 'mode-api-api'
        ..['search'] = <String, Object?>{
          'url': '$_baseUrl/api/search',
          'requestType': 'api',
          'responseType': 'api',
          'method': 'POST',
          'data': <String, Object?>{
            'query': <String, Object?>{
              'keyword': '{{keyword}}',
              'page': '{{page}}',
            },
            'filters': <Object?>['{{keyword}}', 'fixed'],
          },
          'list': 'data.items[]',
          'fields': <String, Object?>{
            'name': '.meta.title',
            'url': '.links[0].href',
          },
        };

      final batch = importer.importPayload(<Object?>[
        defaultRule,
        explicitXPath,
        apiXPath,
        apiApi,
      ]);
      expect(batch.entries.map((entry) => entry.disposition),
          everyElement(StreamRuleImportDisposition.added));

      final defaultStage =
          batch.entries[0].compiled!.stages[StreamRuleStageKind.search]!;
      expect(defaultStage.requestFormat, StreamRuleRequestFormat.xpath);
      expect(defaultStage.responseFormat, StreamRuleResponseFormat.xpath);

      final explicitStage =
          batch.entries[1].compiled!.stages[StreamRuleStageKind.search]!;
      expect(explicitStage.requestFormat, StreamRuleRequestFormat.xpath);
      expect(explicitStage.responseFormat, StreamRuleResponseFormat.xpath);

      final apiXPathStage =
          batch.entries[2].compiled!.stages[StreamRuleStageKind.search]!;
      expect(apiXPathStage.requestFormat, StreamRuleRequestFormat.api);
      expect(apiXPathStage.responseFormat, StreamRuleResponseFormat.xpath);

      final apiApiStage =
          batch.entries[3].compiled!.stages[StreamRuleStageKind.search]!;
      expect(apiApiStage.requestFormat, StreamRuleRequestFormat.api);
      expect(apiApiStage.responseFormat, StreamRuleResponseFormat.api);
    });

    test('builds URL requests with encoded variables and no network access', () {
      final compiled = importer
          .importPayload(_baseRule())
          .entries
          .single
          .compiled!;
      final request = adapter.buildRequest(
        compiled,
        StreamRuleStageKind.search,
        <String, String>{'keyword': 'a b&c'},
      );

      expect(request.method, 'GET');
      expect(request.uri.scheme, 'https');
      expect(request.uri.host, 'alpha.example.test');
      expect(request.uri.queryParameters['q'], 'a b&c');
      expect(request.body, isNull);
      expect(request.format, StreamRuleRequestFormat.xpath);

      expect(
        () => adapter.buildRequest(
          compiled,
          StreamRuleStageKind.search,
          <String, String>{},
        ),
        _throwsRuleCode('missing_template_variable'),
      );
    });

    test('builds POST API nested templates and preserves field types', () {
      final raw = _baseRule()
        ..['search'] = <String, Object?>{
          'url': '$_baseUrl/api/search',
          'requestType': 'api',
          'responseType': 'api',
          'method': 'POST',
          'data': <String, Object?>{
            'query': <String, Object?>{
              'keyword': '{{keyword}}',
              'page': '{{page}}',
            },
            'filters': <Object?>['{{keyword}}', 7, true],
          },
          'list': 'data.items[]',
          'fields': <String, Object?>{
            'name': '.meta.title',
            'url': '.links[0].href',
          },
        };
      final compiled =
          importer.importPayload(raw).entries.single.compiled!;
      final request = adapter.buildRequest(
        compiled,
        StreamRuleStageKind.search,
        <String, String>{'keyword': 'name "quoted"', 'page': '2'},
      );

      expect(request.method, 'POST');
      expect(request.headers['Content-Type'], contains('application/json'));
      final decodedBody = jsonDecode(request.bodyText!) as Map<Object?, Object?>;
      expect(decodedBody, <String, Object?>{
        'query': <String, Object?>{
          'keyword': 'name "quoted"',
          'page': '2',
        },
        'filters': <Object?>['name "quoted"', 7, true],
      });
      expect(request.uri.toString().contains('name'), isFalse);
    });

    test('rejects unsafe URLs and injected headers before building requests',
        () {
      final privateBase = _baseRule(baseUrl: 'https://127.0.0.1');
      final scriptBase = _baseRule(baseUrl: 'javascript:alert(1)');
      final injectedHeader = _copyRule(_baseRule());
      ((injectedHeader['search']! as Map).cast<String, Object?>())['headers'] =
          <String, Object?>{'Accept': 'ok\r\nX-Test: bad'};

      final batch = importer.importPayload(<Object?>[
        privateBase,
        scriptBase,
        injectedHeader,
      ]);
      for (final entry in batch.entries) {
        expect(entry.disposition, StreamRuleImportDisposition.invalid);
      }
      expect(batch.persistedRules, isEmpty);
    });
  });

  group('XPath response parsing', () {
    test('extracts search fields, resolves URLs, and preserves order', () {
      final compiled = importer
          .importPayload(_baseRule())
          .entries
          .single
          .compiled!;
      const body = '''
<rss><channel>
  <li class="hit">
    <span class="name">  Demo   One </span>
    <a href="/watch/1">one</a>
    <img data-src="/img/1.jpg"/>
    <p class="desc">First item</p>
  </li>
  <li class="miss"><span class="name">Ignored</span><a href="/no">no</a></li>
  <li class="hit">
    <span class="name">Demo Two</span>
    <a href="https://beta.example.test/watch/2">two</a>
  </li>
</channel></rss>
''';
      final result = adapter.parseSearchResponse(
        compiled,
        const StreamRuleTransportResponse(statusCode: 200, bodyText: body),
      );

      expect(result, hasLength(2));
      expect(result[0].name, 'Demo One');
      expect(result[0].url!.toString(), 'https://alpha.example.test/watch/1');
      expect(result[0].cover!.toString(), 'https://alpha.example.test/img/1.jpg');
      expect(result[0].description, 'First item');
      expect(result[1].name, 'Demo Two');
      expect(result[1].url!.toString(), 'https://beta.example.test/watch/2');
      expect(result[1].cover, isNull);
    });

    test('supports predicates, attributes, detail root, chapters, and lines', () {
      final raw = _baseRule();
      (raw['search']! as Map<String, Object?>)['list'] =
          "//li[contains(@class,'hit')]";
      final compiled = importer.importPayload(raw).entries.single.compiled!;

      const searchBody = '''
<root>
  <li class="x hit y" data-id="7"><span class="name">Hit</span><a href="/hit">x</a></li>
  <li class="miss" data-id="8"><span class="name">Miss</span><a href="/miss">x</a></li>
</root>
''';
      final search = adapter.parseSearchResponse(
        compiled,
        const StreamRuleTransportResponse(statusCode: 200, bodyText: searchBody),
      );
      expect(search.map((item) => item.name).toList(), <String>['Hit']);

      const detailBody = '''
<article>
  <h1>  Detail   Name </h1>
  <img id="poster" src="/poster.jpg"/>
  <div id="summary">Summary text</div>
</article>
''';
      final detail = adapter.parseDetailResponse(
        compiled,
        const StreamRuleTransportResponse(statusCode: 200, bodyText: detailBody),
      );
      expect(detail.name, 'Detail Name');
      expect(detail.cover!.toString(), 'https://alpha.example.test/poster.jpg');
      expect(detail.description, 'Summary text');

      const chapterBody = '''
<ul id="chapters">
  <li><a href="/ep/1">Episode 1</a></li>
  <li><a href="/ep/2">Episode 2</a></li>
  <li><a href="/ep/1">Episode 1</a></li>
</ul>
''';
      final chapters = adapter.parseChapterResponse(
        compiled,
        const StreamRuleTransportResponse(statusCode: 200, bodyText: chapterBody),
      );
      expect(chapters.map((chapter) => chapter.name).toList(),
          <String>['Episode 1', 'Episode 2', 'Episode 1']);
      expect(chapters.map((chapter) => chapter.url!.toString()).toList(),
          <String>[
        'https://alpha.example.test/ep/1',
        'https://alpha.example.test/ep/2',
        'https://alpha.example.test/ep/1',
      ]);

      const playBody = '''
<video>
  <source label="Line A" src="/stream/1?q=1"/>
  <source label="Line B" src="https://beta.example.test/stream/2"/>
  <source label="Line A" src="/stream/1?q=1"/>
</video>
''';
      final lines = adapter.parsePlayResponse(
        compiled,
        const StreamRuleTransportResponse(statusCode: 200, bodyText: playBody),
      );
      expect(lines.map((line) => line.name).toList(),
          <String>['Line A', 'Line B', 'Line A']);
      expect(lines.map((line) => line.url.toString()).toList(), <String>[
        'https://alpha.example.test/stream/1?q=1',
        'https://beta.example.test/stream/2',
        'https://alpha.example.test/stream/1?q=1',
      ]);
    });

    test('rejects challenge pages, external entities, and unsafe item URLs', () {
      final compiled = importer
          .importPayload(_baseRule())
          .entries
          .single
          .compiled!;

      expect(
        () => adapter.parseSearchResponse(
          compiled,
          const StreamRuleTransportResponse(
            statusCode: 200,
            bodyText: '<html><body>Just a moment...</body></html>',
          ),
        ),
        _throwsRuleCode('challenge_detected'),
      );

      expect(
        () => adapter.parseSearchResponse(
          compiled,
          const StreamRuleTransportResponse(
            statusCode: 200,
            bodyText:
                '<!DOCTYPE foo [<!ENTITY xxe SYSTEM "https://alpha.example.test/x">]><rss>&xxe;</rss>',
          ),
        ),
        _throwsRuleCode('external_entity_rejected'),
      );

      final unsafeUrl = adapter.parseSearchResponse(
        compiled,
        const StreamRuleTransportResponse(
          statusCode: 200,
          bodyText:
              '<rss><li class="hit"><span class="name">Bad</span><a href="javascript:alert(1)">bad</a></li></rss>',
        ),
      );
      expect(unsafeUrl, isEmpty);
    });

    test('skips malformed XPath search items and keeps valid items', () {
      final compiled = importer
          .importPayload(_baseRule())
          .entries
          .single
          .compiled!;
      final items = adapter.parseSearchResponse(
        compiled,
        const StreamRuleTransportResponse(
          statusCode: 200,
          bodyText:
              '<rss>'
              '<li class="hit"><span class="name"></span><a href="/bad-missing-name">x</a></li>'
              '<li class="hit"><span class="name">Bad URL</span><a href="javascript:alert(1)">x</a></li>'
              '<li class="hit"><span class="name">Good</span><a href="/good">x</a></li>'
              '</rss>',
        ),
      );
      expect(items, hasLength(1));
      expect(items.single.name, 'Good');
      expect(items.single.url.toString(), 'https://alpha.example.test/good');
    });
  });

  group('API response parsing and safety limits', () {
    Map<String, Object?> apiRule() => _baseRule()
      ..['search'] = <String, Object?>{
        'url': 'https://alpha.example.test/api/search',
        'requestType': 'api',
        'responseType': 'api',
        'method': 'POST',
        'data': <String, Object?>{'keyword': '{{keyword}}'},
        'list': 'data.items[]',
        'fields': <String, Object?>{
          'name': '.meta.title',
          'url': '.links[0].href',
          'cover': '.meta.cover',
          'id': '.id',
        },
      };

    test('parses POST API/API nested fields with POST template', () {
      final compiled = importer.importPayload(apiRule()).entries.single.compiled!;
      final request = adapter.buildRequest(
        compiled,
        StreamRuleStageKind.search,
        <String, String>{'keyword': 'nested'},
      );
      expect(request.method, 'POST');
      expect(request.bodyText, contains('nested'));

      final body = jsonEncode(<String, Object?>{
        'data': <String, Object?>{
          'items': <Object?>[
            <String, Object?>{
              'id': 'first',
              'meta': <String, Object?>{
                'title': ' Nested   One ',
                'cover': '/cover/1.jpg',
              },
              'links': <Object?>[
                <String, Object?>{'href': '/play/1'},
              ],
            },
            <String, Object?>{
              'id': 'second',
              'meta': <String, Object?>{'title': 'Nested Two'},
              'links': <Object?>[
                <String, Object?>{'href': 'https://beta.example.test/play/2'},
              ],
            },
          ],
        },
      });
      final items = adapter.parseSearchResponse(
        compiled,
        StreamRuleTransportResponse(statusCode: 200, bodyText: body),
      );
      expect(items, hasLength(2));
      expect(items[0].id, 'first');
      expect(items[0].name, 'Nested One');
      expect(items[0].url!.toString(), 'https://alpha.example.test/play/1');
      expect(items[0].cover!.toString(),
          'https://alpha.example.test/cover/1.jpg');
      expect(items[1].name, 'Nested Two');
      expect(items[1].url!.toString(), 'https://beta.example.test/play/2');
    });

    test('skips malformed API search items and keeps valid items', () {
      final compiled = importer.importPayload(apiRule()).entries.single.compiled!;
      final body = jsonEncode(<String, Object?>{
        'data': <String, Object?>{
          'items': <Object?>[
            <String, Object?>{
              'id': 'missing-title',
              'meta': <String, Object?>{'title': '   '},
              'links': <Object?>[
                <String, Object?>{'href': '/play/missing-title'},
              ],
            },
            <String, Object?>{
              'id': 'missing-link',
              'meta': <String, Object?>{'title': 'No Link'},
              'links': <Object?>[],
            },
            <String, Object?>{
              'id': 'unsafe-link',
              'meta': <String, Object?>{'title': 'Unsafe'},
              'links': <Object?>[
                <String, Object?>{'href': 'javascript:alert(1)'},
              ],
            },
            <String, Object?>{
              'id': 'good',
              'meta': <String, Object?>{'title': 'Good API'},
              'links': <Object?>[
                <String, Object?>{'href': '/play/good'},
              ],
            },
          ],
        },
      });
      final items = adapter.parseSearchResponse(
        compiled,
        StreamRuleTransportResponse(statusCode: 200, bodyText: body),
      );
      expect(items, hasLength(1));
      expect(items.single.id, 'good');
      expect(items.single.name, 'Good API');
      expect(items.single.url.toString(), 'https://alpha.example.test/play/good');
    });

    test('rejects API challenge, invalid json, and excessive depth or size', () {
      final compiled = importer.importPayload(apiRule()).entries.single.compiled!;
      final adapterWithTinyLimit = const StreamRuleAdapter(maxResponseBytes: 64);

      expect(
        () => adapter.parseSearchResponse(
          compiled,
          const StreamRuleTransportResponse(
            statusCode: 200,
            bodyText: '<html>captcha challenge</html>',
          ),
        ),
        _throwsRuleCode('challenge_detected'),
      );
      expect(
        () => adapter.parseSearchResponse(
          compiled,
          const StreamRuleTransportResponse(statusCode: 200, bodyText: '{oops'),
        ),
        _throwsRuleCode('invalid_json'),
      );

      Object? deep = <String, Object?>{'leaf': 'ok'};
      for (var i = 0; i < 40; i++) {
        deep = <String, Object?>{'next': deep};
      }
      expect(
        () => adapter.parseSearchResponse(
          compiled,
          StreamRuleTransportResponse(
            statusCode: 200,
            bodyText: jsonEncode(deep),
          ),
        ),
        _throwsRuleCode('json_depth_exceeded'),
      );

      expect(
        () => adapterWithTinyLimit.parseSearchResponse(
          compiled,
          StreamRuleTransportResponse(
            statusCode: 200,
            bodyText: jsonEncode(<String, Object?>{'data': 'x' * 200}),
          ),
        ),
        _throwsRuleCode('response_too_large'),
      );
    });

    test('rejects excessive XML depth', () {
      final compiled = importer
          .importPayload(_baseRule())
          .entries
          .single
          .compiled!;
      final buffer = StringBuffer('<root>');
      for (var i = 0; i < 40; i++) {
        buffer.write('<d>');
      }
      buffer.write('<span class="name">deep</span>');
      for (var i = 0; i < 40; i++) {
        buffer.write('</d>');
      }
      buffer.write('</root>');

      expect(
        () => adapter.parseSearchResponse(
          compiled,
          StreamRuleTransportResponse(statusCode: 200, bodyText: buffer.toString()),
        ),
        _throwsRuleCode('xml_depth_exceeded'),
      );
    });
  });

  group('API/XPath mode', () {
    test('builds POST body and parses XML response with XPath fields', () {
      final raw = _baseRule()
        ..['search'] = <String, Object?>{
          'url': '$_baseUrl/api/search',
          'requestType': 'api',
          'responseType': 'xpath',
          'method': 'POST',
          'data': <String, Object?>{
            'keyword': '{{keyword}}',
            'nested': <String, Object?>{'mode': 'all'},
          },
          'list': '//item',
          'fields': <String, Object?>{
            'name': './/title/text()',
            'url': './/link/text()',
          },
        };
      final compiled = importer.importPayload(raw).entries.single.compiled!;
      final request = adapter.buildRequest(
        compiled,
        StreamRuleStageKind.search,
        <String, String>{'keyword': 'fixture xml'},
      );
      expect(request.method, 'POST');
      final requestBody =
          jsonDecode(request.bodyText!) as Map<Object?, Object?>;
      expect(requestBody['keyword'], 'fixture xml');
      expect(
        (requestBody['nested']! as Map<Object?, Object?>)['mode'],
        'all',
      );

      const xml = '''
<results>
  <item><title>First XML</title><link>/xml/1</link></item>
  <item><title>Second XML</title><link>/xml/2</link></item>
</results>
''';
      final items = adapter.parseSearchResponse(
        compiled,
        const StreamRuleTransportResponse(statusCode: 200, bodyText: xml),
      );
      expect(items.map((item) => item.name).toList(),
          <String>['First XML', 'Second XML']);
      expect(items.map((item) => item.url!.toString()).toList(), <String>[
        'https://alpha.example.test/xml/1',
        'https://alpha.example.test/xml/2',
      ]);
    });
  });

  group('K1 flat rule compatibility', () {
    test('imports all five flat rules without ids and classifies WebView', () {
      final batch = importer.importPayload(<Object?>[
        for (var i = 1; i <= 5; i++) _k1Rule(i),
      ]);
      expect(batch.entries, hasLength(5));
      expect(batch.entries.map((entry) => entry.disposition),
          everyElement(StreamRuleImportDisposition.added));
      expect(batch.entries.map((entry) => entry.rule!.id).toSet(), hasLength(5));
      expect(batch.entries.map((entry) => entry.rule!.id),
          everyElement(startsWith('rule_')));

      expect(batch.entries[0].preview!.requiresWebview, isFalse);
      expect(batch.entries[0].preview!.playReady, isTrue);
      expect(batch.entries[1].preview!.playReady, isTrue);
      expect(batch.entries[2].preview!.playReady, isTrue);

      final webviewEntry = batch.entries[3];
      expect(webviewEntry.disposition, StreamRuleImportDisposition.added);
      expect(webviewEntry.requiresWebview, isTrue);
      expect(webviewEntry.preview!.requiresWebview, isTrue);
      expect(webviewEntry.preview!.requiresAdditionalSupport, isTrue);
      expect(webviewEntry.preview!.compatible, isTrue);
      expect(webviewEntry.preview!.playReady, isFalse);
      expect(webviewEntry.preview!.livePlayable, isFalse);
      expect(webviewEntry.preview!.stateLabel, contains('WebView'));
      expect(webviewEntry.preview!.stateLabel, isNot(contains('可实播')));

      expect(batch.entries[4].preview!.requiresWebview, isFalse);
      expect(batch.entries[4].preview!.playReady, isTrue);
      expect(batch.entries[4].preview!.livePlayable, isFalse);

      final payload = batch.entries[2].rule!.payload;
      expect(payload['api'], '10');
      expect(payload['type'], 'anime');
      expect(payload['muliSources'], isTrue);
      expect(payload['useNativePlayer'], isTrue);
      expect(payload['useWebview'], isFalse);
      expect(payload['userAgent'], '');

      final first = batch.entries[0].rule!;
      final repeated = importer.importPayload(_k1Rule(1)).entries.single.rule!;
      expect(repeated.id, first.id);
      expect(repeated.version, first.version);
    });

    test('builds and parses default/explicit XPath search and chapter roads',
        () {
      final batch = importer.importPayload(<Object?>[
        _k1Rule(1),
        _k1Rule(2),
      ]);
      for (final entry in batch.entries) {
        final compiled = entry.compiled!;
        final searchStage = compiled.stages[StreamRuleStageKind.search]!;
        expect(searchStage.requestFormat, StreamRuleRequestFormat.xpath);
        expect(searchStage.responseFormat, StreamRuleResponseFormat.xpath);

        final request = adapter.buildSearchRequest(
          compiled,
          keyword: _k1Word,
        );
        expect(request.method, 'GET');
        expect(request.uri.scheme, 'https');
        expect(request.uri.host, 'example.org');
        expect(request.uri.path, '/find');
        expect(request.uri.queryParameters['q'], _k1Word);
        expect(request.uri.toString().contains(_k1Word), isFalse);
        expect(request.uri.toString(), contains('%E6%98%9F'));
        expect(request.uri.toString(), contains('%26'));

        const xml = '''
<root>
  <article><a href="/detail/1">星 海&amp;+ S1</a></article>
  <article><a href="detail/2">星 海&amp;+ S2</a></article>
  <article><a href="/detail/1">星 海&amp;+ S1</a></article>
</root>
''';
        final items = adapter.parseSearchResponse(
          compiled,
          const StreamRuleTransportResponse(statusCode: 200, bodyText: xml),
        );
        expect(items.map((item) => item.name).toList(),
            <String>['星 海&+ S1', '星 海&+ S2', '星 海&+ S1']);
        expect(items.map((item) => item.url!.toString()).toList(), <String>[
          'https://example.org/detail/1',
          'https://example.org/detail/2',
          'https://example.org/detail/1',
        ]);

        if (entry.ruleIndex == 0) {
          final chapterRequest = adapter.buildChapterRequest(
            compiled,
            detailUrl: items.first.url,
          );
          expect(chapterRequest.uri.toString(), items.first.url!.toString());

          const chapterXml = '''
<root>
  <section data-road="Road A">
    <a href="/play/1/1">第1集</a>
    <a href="/play/1/2">第2集</a>
  </section>
  <section data-road="Road A">
    <a href="/play/1/1">第1集</a>
  </section>
  <section data-road="Road B">
    <a href="play/2/1">第3集</a>
  </section>
</root>
''';
          final roads = adapter.parseChapterRoadsResponse(
            compiled,
            const StreamRuleTransportResponse(
              statusCode: 200,
              bodyText: chapterXml,
            ),
          );
          expect(roads.map((road) => road.name).toList(),
              <String>['Road A', 'Road A', 'Road B']);
          expect(roads.map((road) => road.index).toList(), <int>[0, 1, 2]);
          expect(roads.map((road) => road.number).toList(), <int>[1, 2, 3]);
          expect(
            roads.map((road) => road.episodes.map((ep) => ep.name).toList()).toList(),
            <List<String>>[
              <String>['第1集', '第2集'],
              <String>['第1集'],
              <String>['第3集'],
            ],
          );
          expect(
            roads.map((road) => road.episodes.map((ep) => ep.url!.toString()).toList()).toList(),
            <List<String>>[
              <String>[
                'https://example.org/play/1/1',
                'https://example.org/play/1/2',
              ],
              <String>['https://example.org/play/1/1'],
              <String>['https://example.org/play/2/1'],
            ],
          );
          expect(
            roads.first.episodes.first.roadNumber,
            1,
          );
          expect(roads[1].episodes.first.roadName, 'Road A');
        }
      }
    });

    test('API/XPath rule encodes query, resolves source templates, parses roads',
        () {
      final batch = importer.importPayload(_k1Rule(3));
      final entry = batch.entries.single;
      expect(entry.disposition, StreamRuleImportDisposition.added);
      final compiled = entry.compiled!;
      final request = adapter.buildSearchRequest(
        compiled,
        keyword: _k1Word,
      );
      expect(request.method, 'GET');
      expect(request.uri.path, '/find');
      expect(request.uri.queryParameters['q'], _k1Word);
      expect(request.uri.toString().contains(_k1Word), isFalse);

      final body = jsonEncode(<String, Object?>{
        'list': <Object?>[
          <String, Object?>{'name': '星 海&+ S1', 'id': 'src 1'},
          <String, Object?>{'name': '星 海&+ S2', 'id': 'src/2'},
        ],
      });
      final items = adapter.parseSearchResponse(
        compiled,
        StreamRuleTransportResponse(statusCode: 200, bodyText: body),
      );
      expect(items.map((item) => item.name).toList(),
          <String>['星 海&+ S1', '星 海&+ S2']);
      expect(items.map((item) => item.source).toList(),
          <String>['src 1', 'src/2']);
      expect(items.map((item) => item.id).toList(), <String>['src 1', 'src/2']);
      expect(items[0].url!.pathSegments.last, 'src 1');
      expect(items[1].url!.pathSegments.last, 'src/2');
      expect(items[0].url!.toString().contains(' '), isFalse);

      final chapterRequest = adapter.buildChapterRequest(
        compiled,
        detailUrl: items.first.url,
      );
      expect(chapterRequest.method, 'GET');
      expect(chapterRequest.uri.host, 'example.org');
      expect(chapterRequest.uri.pathSegments, <String>['detail', 'src 1']);

      const chapterXml = '''
<root>
  <section data-road="Road A"><a href="/play/1/1">第1集</a></section>
  <section data-road="Road A"><a href="/play/1/1">第1集</a></section>
</root>
''';
      final roads = adapter.parseChapterRoadsResponse(
        compiled,
        const StreamRuleTransportResponse(
          statusCode: 200,
          bodyText: chapterXml,
        ),
      );
      expect(roads.map((road) => road.name).toList(),
          <String>['Road A', 'Road A']);
      expect(
        roads.map((road) => road.episodes.first.name).toList(),
        <String>['第1集', '第1集'],
      );
    });

    test('API/API POST template and nested chapters preserve order and repeats',
        () {
      final entry = importer.importPayload(_k1Rule(5)).entries.single;
      expect(entry.disposition, StreamRuleImportDisposition.added);
      final compiled = entry.compiled!;
      final searchStage = compiled.stages[StreamRuleStageKind.search]!;
      expect(searchStage.requestFormat, StreamRuleRequestFormat.api);
      expect(searchStage.responseFormat, StreamRuleResponseFormat.api);

      final request = adapter.buildSearchRequest(
        compiled,
        keyword: _k1Word,
      );
      expect(request.method, 'POST');
      expect(request.uri.path, '/find');
      expect(request.uri.hasQuery, isFalse);
      expect(request.headers['Content-Type'], contains('application/json'));
      final body =
          jsonDecode(request.bodyText!) as Map<Object?, Object?>;
      expect(body['keyword'], _k1Word);

      final searchBody = jsonEncode(<String, Object?>{
        'list': <Object?>[
          <String, Object?>{'name': '星 海&+ S5', 'id': 'src 1'},
        ],
      });
      final searchItems = adapter.parseSearchResponse(
        compiled,
        StreamRuleTransportResponse(statusCode: 200, bodyText: searchBody),
      );
      expect(searchItems.single.name, '星 海&+ S5');
      expect(searchItems.single.source, 'src 1');
      expect(searchItems.single.url, isNull);

      final chapterRequest = adapter.buildChapterRequest(
        compiled,
        source: 'src 1',
      );
      expect(chapterRequest.uri.pathSegments, <String>['detail', 'src 1']);

      final nestedBody = jsonEncode(<String, Object?>{
        'roads': <Object?>[
          <String, Object?>{
            'name': 'Road 1',
            'eps': <Object?>[
              <String, Object?>{'num': '第1话', 'key': 'ep1'},
              <String, Object?>{'num': '第2话', 'key': 'ep 2'},
            ],
          },
          <String, Object?>{
            'name': 'Road 1',
            'eps': <Object?>[
              <String, Object?>{'num': '第1话', 'key': 'ep1'},
            ],
          },
          <String, Object?>{'name': 'Road 2', 'eps': <Object?>[]},
        ],
      });
      final roads = adapter.parseChapterRoadsResponse(
        compiled,
        StreamRuleTransportResponse(
          statusCode: 200,
          bodyText: nestedBody,
        ),
      );
      expect(roads.map((road) => road.name).toList(),
          <String>['Road 1', 'Road 1', 'Road 2']);
      expect(roads.map((road) => road.number).toList(), <int>[1, 2, 3]);
      expect(roads.map((road) => road.episodes.length).toList(), <int>[2, 1, 0]);
      expect(
        roads.map((road) => road.episodes.map((ep) => ep.name).toList()).toList(),
        <List<String>>[
          <String>['第1话', '第2话'],
          <String>['第1话'],
          <String>[],
        ],
      );
      expect(roads[0].episodes[0].rawUrl, 'ep1');
      expect(roads[0].episodes[1].rawUrl, 'ep 2');
      expect(roads[0].episodes[0].url!.toString(), 'https://example.org/ep1');
      expect(roads[0].episodes[1].url!.pathSegments.last, 'ep 2');

      final chapters = adapter.parseChapterResponse(
        compiled,
        StreamRuleTransportResponse(statusCode: 200, bodyText: nestedBody),
      );
      expect(chapters.map((chapter) => chapter.name).toList(),
          <String>['第1话', '第2话', '第1话']);

      final pageRequest = adapter.buildEpisodePageRequest(
        compiled,
        source: 'src 1',
        chapter: chapters[1],
      );
      expect(pageRequest.method, 'GET');
      expect(pageRequest.uri.host, 'example.org');
      expect(pageRequest.uri.pathSegments,
          <String>['play', 'src 1', '1', 'ep 2']);
      expect(pageRequest.uri.toString().contains(' '), isFalse);
      expect(pageRequest.uri.toString(), contains('%20'));
    });

    test('delimited chapters preserve roads and repeats; WebView not playable',
        () {
      final entry = importer.importPayload(_k1Rule(4)).entries.single;
      expect(entry.disposition, StreamRuleImportDisposition.added);
      expect(entry.requiresWebview, isTrue);
      expect(entry.preview!.requiresWebview, isTrue);
      expect(entry.preview!.playReady, isFalse);
      expect(entry.preview!.livePlayable, isFalse);
      expect(entry.preview!.stateLabel, contains('WebView'));
      expect(entry.preview!.stateLabel, isNot(contains('可实播')));

      final compiled = entry.compiled!;
      final chapterRequest = adapter.buildChapterRequest(
        compiled,
        source: 'src 1',
      );
      expect(chapterRequest.uri.pathSegments, <String>['detail', 'src 1']);

      const delimitedBody = r'''
{
  "data": {
    "vod_play_from": "Road A$$$Road B$$$Road A",
    "vod_play_url": "第1话$https://example.org/e1#第2话$/e2$$$第3话$e3$$$第1话$https://example.org/e1"
  }
}
''';
      final roads = adapter.parseChapterRoadsResponse(
        compiled,
        const StreamRuleTransportResponse(
          statusCode: 200,
          bodyText: delimitedBody,
        ),
      );
      expect(roads.map((road) => road.name).toList(),
          <String>['Road A', 'Road B', 'Road A']);
      expect(roads.map((road) => road.index).toList(), <int>[0, 1, 2]);
      expect(roads.map((road) => road.number).toList(), <int>[1, 2, 3]);
      expect(roads.map((road) => road.episodes.length).toList(), <int>[2, 1, 1]);
      expect(
        roads.map((road) => road.episodes.map((ep) => ep.name).toList()).toList(),
        <List<String>>[
          <String>['第1话', '第2话'],
          <String>['第3话'],
          <String>['第1话'],
        ],
      );
      expect(
        roads
            .map((road) => road.episodes.map((ep) => ep.url!.toString()).toList())
            .toList(),
        <List<String>>[
          <String>['https://example.org/e1', 'https://example.org/e2'],
          <String>['https://example.org/e3'],
          <String>['https://example.org/e1'],
        ],
      );
      expect(roads[0].episodes[0].rawUrl, 'https://example.org/e1');
      expect(roads[0].episodes[1].rawUrl, '/e2');

      final chapters = adapter.parseChapterResponse(
        compiled,
        const StreamRuleTransportResponse(
          statusCode: 200,
          bodyText: delimitedBody,
        ),
      );
      final pageRequest = adapter.buildEpisodePageRequest(
        compiled,
        source: 'src 1',
        chapter: chapters[2],
      );
      expect(pageRequest.uri.pathSegments,
          <String>['play', 'src 1', '2', 'e3']);
    });

    test('persists normalized envelopes for replay and retains safety limits',
        () {      final entry = importer.importPayload(_k1Rule(5)).entries.single;
      final rule = entry.rule!;
      expect(rule.id, startsWith('rule_'));
      final envelope = rule.toJson();
      expect(envelope['schema'], 'vela.stream_rule.v1');
      expect((envelope['rule']! as Map)['baseURL'], _k1Base);
      expect(envelope['id'], rule.id);
      expect(envelope['version'], rule.version);

      final restored = importer.importPersistedJson(jsonEncode(envelope));
      final restoredEntry = restored.entries.single;
      expect(restoredEntry.disposition, StreamRuleImportDisposition.added);
      expect(restoredEntry.rule!.id, rule.id);
      expect(restoredEntry.rule!.version, rule.version);
      expect(restoredEntry.compiled, isNotNull);
      final replayed = adapter.buildSearchRequest(
        restoredEntry.compiled!,
        keyword: _k1Word,
      );
      expect(replayed.method, 'POST');
      expect(
        (jsonDecode(replayed.bodyText!) as Map<Object?, Object?>)['keyword'],
        _k1Word,
      );

      final loopback = importer.importPayload(
        _k1Rule(1, baseURL: 'http://127.0.0.1:19081/'),
      );
      expect(loopback.entries.single.disposition,
          StreamRuleImportDisposition.invalid);
      expect(loopback.persistedRules, isEmpty);

      final dangerous = _copyRule(_k1Rule(5));
      final apiConfig =
          (dangerous['searchApiConfig']! as Map).cast<String, Object?>();
      final requestConfig =
          (apiConfig['request']! as Map).cast<String, Object?>();
      requestConfig['script'] = 'run()';
      expect(
        importer.importPayload(dangerous).entries.single.disposition,
        StreamRuleImportDisposition.invalid,
      );
    });

    test('string views redact request and rule canaries', () {
      const canary = 'canary-7f3a9c';
      final rule = _k1Rule(1);
      rule['description'] = 'fixture $canary';
      final entry = importer.importPayload(rule).entries.single;
      expect(entry.disposition, StreamRuleImportDisposition.added);
      final compiled = entry.compiled!;
      final preview = entry.preview!;
      final document = entry.rule!;

      final searchRequest = adapter.buildSearchRequest(
        compiled,
        keyword: canary,
      );
      final postEntry = importer.importPayload(_k1Rule(5)).entries.single;
      final postRequest = adapter.buildSearchRequest(
        postEntry.compiled!,
        keyword: canary,
      );
      final pageRequest = adapter.buildEpisodePageRequest(
        postEntry.compiled!,
        source: canary,
        chapter: StreamRuleChapter(
          name: 'fixture',
          rawUrl: 'ep-$canary',
          roadNumber: 2,
        ),
      );

      for (final rendered in <String>[
        searchRequest.toString(),
        pageRequest.toString(),
        postRequest.toString(),
      ]) {
        expect(rendered.contains(canary), isFalse);
        expect(rendered.contains('example.org'), isFalse);
        expect(rendered.contains('/find'), isFalse);
        expect(rendered.contains('/play'), isFalse);
      }
      for (final rendered in <String>[
        preview.toString(),
        jsonEncode(preview.toJson()),
        entry.toString(),
        jsonEncode(entry.toJson()),
        document.toString(),
        const StreamRuleFormatException('unsafe_url', canary).toString(),
      ]) {
        expect(rendered.contains(canary), isFalse);
      }

      final invalidRule = _baseRule();
      (invalidRule['search']! as Map<String, Object?>)['url'] =
          'javascript:alert("$canary")';
      final invalidEntry = importer.importPayload(invalidRule).entries.single;
      expect(invalidEntry.disposition, StreamRuleImportDisposition.invalid);
      expect(invalidEntry.preview, isNull);
      final invalidRendered = <String>[
        invalidEntry.toString(),
        jsonEncode(invalidEntry.toJson()),
        ...invalidEntry.diagnostics.map((item) => item.toString()),
        ...invalidEntry.diagnostics.map((item) => '${item.code} ${item.message}'),
      ].join('\n');
      expect(invalidRendered.contains(canary), isFalse);
    });
  });

  group('Wave A HTML5, XPath, referer/usePost and safety compatibility', () {
    test('parses malformed HTML5 search and chapter pages through XPath', () {
      final raw = _baseRule();
      final search = raw['search']! as Map<String, Object?>;
      search['list'] = "//li[contains(@class,'hit')]";
      search['name'] = './/a/text()';
      search['result'] = './/a/@href';
      search['cover'] = './/img/@src';
      final chapter = raw['chapter']! as Map<String, Object?>;
      chapter['list'] = "//ul[@id='chapters']/li";
      chapter['name'] = './/a/text()';
      chapter['result'] = './/a/@href';
      final compiled = importer.importPayload(raw).entries.single.compiled!;

      const searchBody = '''<!DOCTYPE html>
<html><head><meta charset="utf-8"><link rel="stylesheet" href="/s.css"></head>
<body><script>if(a<b){}</script>
<ul><li class="hit item"><a href="/w/1">Demo&nbsp;One</a><img src="/c1.jpg"><br></li>
<li class="hit item"><a href="/w/2">Demo Two</a><img src="/c2.jpg"><br></li></ul>
</body></html>''';
      final items = adapter.parseSearchResponse(
        compiled,
        const StreamRuleTransportResponse(
          statusCode: 200,
          bodyText: searchBody,
        ),
      );
      expect(items.map((item) => item.name).toList(), <String>[
        'Demo One',
        'Demo Two',
      ]);
      expect(items[0].url.toString(), 'https://alpha.example.test/w/1');
      expect(items[0].cover.toString(), 'https://alpha.example.test/c1.jpg');
      expect(items[1].url.toString(), 'https://alpha.example.test/w/2');

      const chapterBody = '''<!doctype html><html><body><ul id="chapters">
<li><a href="/ep/1">Ep&nbsp;1</a><br></li>
<li><a href="/ep/2">Ep 2</a></li></ul></body></html>''';
      final chapters = adapter.parseChapterResponse(
        compiled,
        const StreamRuleTransportResponse(
          statusCode: 200,
          bodyText: chapterBody,
        ),
      );
      expect(chapters.map((item) => item.name).toList(), <String>[
        'Ep 1',
        'Ep 2',
      ]);
      expect(chapters[0].url.toString(), 'https://alpha.example.test/ep/1');
    });

    test('supports union, parent, following-sibling, booleans, functions and numeric comparisons', () {
      List<StreamRuleSearchItem> parse(
        String selector,
        String body, {
        String name = './/span/text()',
        String result = './/a/@href',
      }) {
        final raw = _baseRule();
        final search = raw['search']! as Map<String, Object?>;
        search['list'] = selector;
        search['name'] = name;
        search['result'] = result;
        final entry = importer.importPayload(raw).entries.single;
        expect(
          entry.disposition,
          StreamRuleImportDisposition.added,
          reason: '$selector ${_diagnosticCodes(entry)}',
        );
        return adapter.parseSearchResponse(
          entry.compiled!,
          StreamRuleTransportResponse(statusCode: 200, bodyText: body),
        );
      }

      final unionBody = '<div class="a"><span class="name">Union A</span>'
          '<a href="/a">x</a></div>'
          '<div class="b"><span class="name">Union B</span>'
          '<a href="/b">x</a></div>';
      final union = parse(
        "//div[@class='a'] | //div[@class='b']",
        unionBody,
      );
      expect(union.map((item) => item.name).toList(), <String>[
        'Union A',
        'Union B',
      ]);

      final parent = parse(
        "//span[@class='name']/..",
        '<section><span class="name">Parent</span><a href="/parent">x</a></section>',
      );
      expect(parent.single.name, 'Parent');
      expect(parent.single.url.toString(), 'https://alpha.example.test/parent');

      final sibling = parse(
        "//a[@class='start']/following-sibling::a[@class='target']",
        '<div><a class="start" href="/s">Start</a>'
        '<a class="target" href="/target">Target</a></div>',
        name: '.',
        result: '@href',
      );
      expect(sibling.single.name, 'Target');
      expect(sibling.single.url.toString(), 'https://alpha.example.test/target');

      final listBody = '<ul>'
          '<li class="hit" data-ok="yes" id="row-1" data-id="5">'
          '<span class="name"> Needle   Item </span><a href="/1">1</a></li>'
          '<li class="hit" data-alt="yes" id="row-2" data-id="15">'
          '<span class="name">Second</span><a href="/2">2</a></li>'
          '<li class="miss" id="other" data-id="25">'
          '<span class="name">Needle Three</span><a href="/3">3</a></li>'
          '</ul>';
      expect(
        parse("//li[@class='hit' and @data-ok='yes']", listBody)
            .map((item) => item.name)
            .toList(),
        <String>['Needle Item'],
      );
      expect(
        parse("//li[@class='hit' or @data-alt='yes']", listBody)
            .map((item) => item.name)
            .toList(),
        <String>['Needle Item', 'Second'],
      );
      expect(
        parse("//li[not(@class='miss')]", listBody)
            .map((item) => item.name)
            .toList(),
        <String>['Needle Item', 'Second'],
      );
      expect(
        parse("//li[starts-with(@id,'row-')]", listBody)
            .map((item) => item.name)
            .toList(),
        <String>['Needle Item', 'Second'],
      );
      expect(
        parse("//li[contains(., 'Needle')]", listBody)
            .map((item) => item.name)
            .toList(),
        <String>['Needle Item', 'Needle Three'],
      );
      expect(
        parse(
          "//li[normalize-space(.//span) = 'Needle Item']",
          listBody,
        ).map((item) => item.name).toList(),
        <String>['Needle Item'],
      );
      expect(
        parse("//li[position() = last() - 1]", listBody)
            .map((item) => item.name)
            .toList(),
        <String>['Second'],
      );
      expect(
        parse("//li[@data-id > 10]", listBody)
            .map((item) => item.name)
            .toList(),
        <String>['Second', 'Needle Three'],
      );
      expect(
        parse("//li[@data-id < 10]", listBody)
            .map((item) => item.name)
            .toList(),
        <String>['Needle Item'],
      );
    });

    test('K1 XPath usePost builds POST and referer is applied to default headers', () {
      final rule = _k1Rule(1)
        ..['usePost'] = true
        ..['referer'] = 'https://example.org/referrer';
      final entry = importer.importPayload(rule).entries.single;
      expect(entry.disposition, StreamRuleImportDisposition.added);
      final request = adapter.buildSearchRequest(
        entry.compiled!,
        keyword: _k1Word,
      );
      expect(request.method, 'POST');
      expect(request.uri.hasQuery, isFalse);
      expect(Uri.splitQueryString(request.bodyText!)['q'], _k1Word);
      expect(request.headers['Referer'], 'https://example.org/referrer');

      final getEntry = importer
          .importPayload(_k1Rule(1)..['referer'] = 'https://example.org/r')
          .entries
          .single;
      final getRequest = adapter.buildSearchRequest(
        getEntry.compiled!,
        keyword: _k1Word,
      );
      expect(getRequest.method, 'GET');
      expect(getRequest.headers['Referer'], 'https://example.org/r');

      final declarative = importer
          .importPayload(
            _baseRule()..['referer'] = 'https://alpha.example.test/page',
          )
          .entries
          .single;
      expect(
        adapter
            .buildSearchRequest(declarative.compiled!, keyword: 'q')
            .headers['Referer'],
        'https://alpha.example.test/page',
      );
    });

    test('accepts declarative Kazumi metadata fields and rejects execution keys/values', () {
      final benign = _baseRule()
        ..['referer'] = 'https://alpha.example.test/ref'
        ..['useLegacyParser'] = true
        ..['adBlocker'] = <String>['#ad', '.banner']
        ..['antiCrawlerEnabled'] = true
        ..['identifier'] = 'local-fixture-id'
        ..['customMeta'] = <String, Object?>{'note': 'declarative metadata'};
      final benignEntry = importer.importPayload(benign).entries.single;
      expect(
        benignEntry.disposition,
        StreamRuleImportDisposition.added,
        reason: _diagnosticCodes(benignEntry).join(','),
      );

      for (final key in <String>['script', 'command', 'shell', 'eval']) {
        final malicious = _baseRule()..[key] = 'run()';
        final entry = importer.importPayload(malicious).entries.single;
        expect(
          entry.disposition,
          StreamRuleImportDisposition.invalid,
          reason: key,
        );
        expect(_diagnosticCodes(entry), contains('dangerous_field'), reason: key);
      }
      final cookie = _baseRule()..['cookie'] = 'session=abc';
      expect(
        importer.importPayload(cookie).entries.single.disposition,
        StreamRuleImportDisposition.invalid,
      );
      final dangerousValue = _baseRule();
      (dangerousValue['search']! as Map<String, Object?>)['description'] =
          '<script>alert(1)</script>';
      expect(
        importer.importPayload(dangerousValue).entries.single.disposition,
        StreamRuleImportDisposition.invalid,
      );
      final dangerousUrl = _baseRule();
      (dangerousUrl['search']! as Map<String, Object?>)['url'] =
          'javascript:alert(1)';
      expect(
        importer.importPayload(dangerousUrl).entries.single.disposition,
        StreamRuleImportDisposition.invalid,
      );
    });
  });

  group('I-KAZUMI-FIX2 rule compatibility and safety', () {
    const importer = StreamRuleImporter();

    test('allows declarative antiCrawlerConfig keys and rejects execution', () {
      final benign = _baseRule()
        ..['antiCrawlerConfig'] = <String, Object?>{
          'enabled': true,
          'captchaType': 2,
          'captchaImage': "//img[@class='captcha']",
          'captchaInput': "//input[@id='answer']",
          'captchaButton': "//button[@type='submit']",
          'captchaDetectType': 1,
          'captchaDetectValue': "//form[@class='verify']",
          'captchaScript': '',
        };
      final benignEntry = importer.importPayload(benign).entries.single;
      expect(
        benignEntry.disposition,
        StreamRuleImportDisposition.added,
        reason: _diagnosticCodes(benignEntry).join(','),
      );

      final hiddenScript = _baseRule()
        ..['antiCrawlerConfig'] = <String, Object?>{'customScript': 'run()'};
      final hiddenEntry = importer.importPayload(hiddenScript).entries.single;
      expect(hiddenEntry.disposition, StreamRuleImportDisposition.invalid);
      expect(_diagnosticCodes(hiddenEntry), contains('dangerous_field'));

      final executableScript = _baseRule()
        ..['antiCrawlerConfig'] = <String, Object?>{
          'captchaScript': 'eval(1)',
        };
      final executableEntry =
          importer.importPayload(executableScript).entries.single;
      expect(executableEntry.disposition, StreamRuleImportDisposition.invalid);
      expect(_diagnosticCodes(executableEntry), contains('dangerous_value'));

      final topLevelScript = _baseRule()..['captchaScript'] = '';
      final topLevelEntry =
          importer.importPayload(topLevelScript).entries.single;
      expect(topLevelEntry.disposition, StreamRuleImportDisposition.invalid);
      expect(_diagnosticCodes(topLevelEntry), contains('dangerous_field'));

      final secret = _baseRule()
        ..['antiCrawlerConfig'] = <String, Object?>{'captchaToken': 'abc'};
      final secretEntry = importer.importPayload(secret).entries.single;
      expect(secretEntry.disposition, StreamRuleImportDisposition.invalid);
      expect(_diagnosticCodes(secretEntry), contains('secret_field'));
    });

    test('K1 API flat episodes with episodePage compile and build requests', () {
      const base = 'https://beta.example.test';
      final raw = <String, Object?>{
        'name': 'Flat API Fixture',
        'version': '1',
        'api': '10',
        'type': 'anime',
        'baseURL': base,
        'useWebview': true,
        'useNativePlayer': true,
        'searchMode': 'api',
        'searchApiConfig': <String, Object?>{
          'request': <String, Object?>{
            'method': 'POST',
            'url': '$base/api/search',
            'query': <String, Object?>{'limit': 30},
            'bodyType': 'json',
            'body': <String, Object?>{'keyword': '@keyword'},
          },
          'listPath': r'$.data[*]',
          'namePath': r'$.name_cn',
          'sourcePath': r'$.id',
          'sourceTemplate': '',
        },
        'chapterMode': 'api',
        'chapterApiConfig': <String, Object?>{
          'request': <String, Object?>{
            'method': 'GET',
            'url': '$base/api/episodes',
            'headers': {'X-Chapter': 'detail'},
            'query': <String, Object?>{'subject_id': '@source'},
          },
          'format': 'nested',
          'roadsPath': '',
          'roadNamePath': '',
          'episodesPath': r'$.data[*]',
          'episodeNamePath': r'$.sort',
          'episodeUrlPath': r'$.sort',
          'episodePage': <String, Object?>{
            'url': '$base/subject/@source',
            'query': <String, Object?>{'ep': '@episodeUrl', 'index': '@episodeIndex', 'number': '@episodeNumber'},
          },
        },
      };
      final entry = importer.importPayload(raw).entries.single;
      expect(
        entry.disposition,
        StreamRuleImportDisposition.added,
        reason: _diagnosticCodes(entry).join(','),
      );
      final compiled = entry.compiled!;
      const adapter = StreamRuleAdapter();
      final search = adapter.buildSearchRequest(compiled, keyword: '星');
      expect(search.method, 'POST');
      expect(search.uri.toString(), '$base/api/search?limit=30');
      expect(search.body, <String, Object?>{'keyword': '星'});

      final items = adapter.parseSearchResponse(
        compiled,
        StreamRuleTransportResponse(
          statusCode: 200,
          bodyText: jsonEncode(<String, Object?>{
            'data': <Object?>[
              <String, Object?>{'id': 42, 'name_cn': 'Target'},
            ],
          }),
        ),
      );
      expect(items.single.source, '42');
      expect(items.single.name, 'Target');

      final chapterRequest = adapter.buildChapterRequest(
        compiled,
        source: items.single.source!,
      );
      expect(chapterRequest.uri.path, '/api/episodes');
      expect(chapterRequest.uri.queryParameters['subject_id'], '42');

      final roads = adapter.parseChapterRoadsResponse(
        compiled,
        StreamRuleTransportResponse(
          statusCode: 200,
          bodyText: jsonEncode(<String, Object?>{
            'data': <Object?>[
              <String, Object?>{'sort': 1},
              <String, Object?>{'sort': 2},
            ],
          }),
        ),
      );
      expect(roads, hasLength(1));
      expect(roads.single.name, '');
      expect(
        roads.single.episodes.map((episode) => episode.name).toList(),
        <String>['1', '2'],
      );
      final playRequest = adapter.buildEpisodePageRequest(
        compiled,
        source: items.single.source!,
        chapter: roads.single.episodes.first,
      );
      expect(playRequest.uri.path, '/subject/42');
      expect(playRequest.uri.queryParameters['ep'], '1');
      expect(chapterRequest.headers['X-Chapter'], 'detail');
      expect(playRequest.headers['X-Chapter'], 'detail');
      final second = adapter.buildEpisodePageRequest(compiled, source: '42', chapter: roads.single.episodes.last);
      expect(second.uri.queryParameters['index'], '1');
      expect(second.uri.queryParameters['number'], '2');
    });

    test('API search id resolves chapter detail URL from baseURL', () {
      const base = 'https://gamma.example.test/media/';
      final raw = <String, Object?>{
        'name': 'API XPath Detail Fallback',
        'version': '1',
        'baseURL': base,
        'useWebview': true,
        'useNativePlayer': true,
        'searchMode': 'api',
        'searchApiConfig': <String, Object?>{
          'request': <String, Object?>{
            'method': 'GET',
            'url': 'https://gamma.example.test/api/suggest',
            'query': <String, Object?>{'wd': '@keyword'},
          },
          'listPath': r'$.list[*]',
          'namePath': r'$.name',
          'sourcePath': r'$.id',
        },
        'chapterMode': 'xpath',
        'chapterRoads': "//ul[@class='list']",
        'chapterResult': './/li/a',
      };
      final entry = importer.importPayload(raw).entries.single;
      expect(
        entry.disposition,
        StreamRuleImportDisposition.added,
        reason: _diagnosticCodes(entry).join(','),
      );
      const adapter = StreamRuleAdapter();
      final items = adapter.parseSearchResponse(
        entry.compiled!,
        StreamRuleTransportResponse(
          statusCode: 200,
          bodyText: jsonEncode(<String, Object?>{
            'list': <Object?>[
              <String, Object?>{'id': 982, 'name': 'Target'},
            ],
          }),
        ),
      );
      final chapterRequest = adapter.buildChapterRequest(
        entry.compiled!,
        source: items.single.source!,
        detailUrl: items.single.url,
      );
      expect(chapterRequest.uri.toString(), '${base}982');
    });

    test('relative double-slash XPath keeps positional div scope', () {
      final raw = <String, Object?>{
        'name': 'Relative Double Slash Fixture',
        'version': '1',
        'baseURL': 'https://delta.example.test/',
        'useWebview': false,
        'searchMode': 'xpath',
        'searchURL': '/search?wd=@keyword',
        'searchList': "//div[@class='hit']",
        'searchName': '//div[2]/text()',
        'searchResult': '//a/@href',
        'chapterMode': 'xpath',
        'chapterRoads': "//div[@class='road']",
        'chapterResult': '//a',
      };
      final entry = importer.importPayload(raw).entries.single;
      expect(
        entry.disposition,
        StreamRuleImportDisposition.added,
        reason: _diagnosticCodes(entry).join(','),
      );
      const adapter = StreamRuleAdapter();
      final items = adapter.parseSearchResponse(
        entry.compiled!,
        StreamRuleTransportResponse(
          statusCode: 200,
          bodyText:
              '<html><body>'
              '<div class="hit"><div>10集全</div><div>Target Second Season</div>'
              '<a href="/work/26976.html">x</a></div>'
              '<div class="hit"><div>28</div><div>Target First Season</div>'
              '<a href="/work/32644.html">x</a></div>'
              '</body></html>',
        ),
      );
      expect(
        items.map((item) => item.name).toList(),
        <String>['Target Second Season', 'Target First Season'],
      );
      expect(
        items.map((item) => item.url.toString()).toList(),
        <String>[
          'https://delta.example.test/work/26976.html',
          'https://delta.example.test/work/32644.html',
        ],
      );
    });
  });

  group('form POST and XPath POST compatibility', () {
    test('API form and urlencoded body types serialize form bodies', () {
      for (final bodyType in const <String>['form', 'urlencoded']) {
        final raw = _k1Rule(5)
          ..['searchApiConfig'] = <String, Object?>{
            'request': <String, Object?>{
              'url': '/api/search',
              'method': 'POST',
              'bodyType': bodyType,
              'body': <String, Object?>{
                'keyword': '@keyword',
                'page': '@page',
                'flag': true,
              },
            },
            'listPath': 'items',
            'namePath': '.name',
            'sourcePath': '.id',
          };
        final entry = importer.importPayload(raw).entries.single;
        expect(
          entry.disposition,
          StreamRuleImportDisposition.added,
          reason: '${_diagnosticCodes(entry)}',
        );
        final request = adapter.buildSearchRequest(
          entry.compiled!,
          keyword: '星 海',
          page: 2,
        );
        expect(request.method, 'POST');
        expect(
          request.headers['Content-Type'],
          'application/x-www-form-urlencoded; charset=utf-8',
        );
        expect(Uri.splitQueryString(request.bodyText!), <String, String>{
          'keyword': '星 海',
          'page': '2',
          'flag': 'true',
        });
      }
    });

    test('XPath POST allows string and form map bodies', () {
      final raw = _baseRule()
        ..['search'] = <String, Object?>{
          'url': '$_baseUrl/search',
          'requestType': 'xpath',
          'method': 'POST',
          'body': 'q=@keyword&page=@page',
          'list': "//li[@class='hit']",
          'name': ".//span[@class='name']/text()",
          'result': ".//a/@href",
        };
      final entry = importer.importPayload(raw).entries.single;
      expect(
        entry.disposition,
        StreamRuleImportDisposition.added,
        reason: '${_diagnosticCodes(entry)}',
      );
      final stringRequest = adapter.buildSearchRequest(
        entry.compiled!,
        keyword: '星 海&+',
      );
      expect(stringRequest.method, 'POST');
      expect(
        stringRequest.headers['Content-Type'],
        'application/x-www-form-urlencoded; charset=utf-8',
      );
      expect(Uri.splitQueryString(stringRequest.bodyText!), <String, String>{
        'q': '星 海&+',
        'page': '1',
      });

      final mapRaw = _baseRule()
        ..['search'] = <String, Object?>{
          'url': '$_baseUrl/search',
          'requestType': 'xpath',
          'method': 'POST',
          'body': <String, Object?>{'q': '@keyword', 'limit': 30},
          'list': "//li[@class='hit']",
          'name': ".//span[@class='name']/text()",
          'result': ".//a/@href",
        };
      final mapEntry = importer.importPayload(mapRaw).entries.single;
      expect(
        mapEntry.disposition,
        StreamRuleImportDisposition.added,
        reason: '${_diagnosticCodes(mapEntry)}',
      );
      final mapRequest = adapter.buildSearchRequest(
        mapEntry.compiled!,
        keyword: '星',
      );
      expect(mapRequest.method, 'POST');
      expect(Uri.splitQueryString(mapRequest.bodyText!), <String, String>{
        'q': '星',
        'limit': '30',
      });
    });
  });
}
