import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_import.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';

const String _baseUrl = 'https://alpha.example.test';
const Set<String> _approvedHosts = <String>{
  'alpha.example.test',
  'cdn.example.test',
};

const String _xpathSearchBody = '''
<root>
  <li class="hit"><span class="name">Season 1 Wrong</span><a href="/work/1">one</a></li>
  <li class="hit"><span class="name">Season 2 Right</span><a href="/work/2">two</a></li>
</root>
''';

const String _xpathChapterBody = '''
<root>
  <div class="road" data-road="线路一">
    <a href="/play/1">第1集</a>
    <a href="/play/2">第2集</a>
  </div>
  <div class="road" data-road="线路二">
    <a href="/play/3">第3集</a>
  </div>
</root>
''';

Map<String, Object?> _k1XPathRule() => <String, Object?>{
  'name': 'K1 XPath Relative',
  'baseUrl': _baseUrl,
  'searchMode': 'xpath',
  'searchURL': '/search?q=@keyword',
  'searchList': "//li[@class='hit']",
  'searchName': ".//span[@class='name']/text()",
  'searchResult': ".//a/@href",
  'chapterMode': 'xpath',
  'chapterRoads': "//div[@class='road']",
  'chapterResult': './a',
  'userAgent': 'VelaFixture/1.0',
};

Map<String, Object?> _k1ApiNestedRule({bool postEpisodePage = false}) =>
    <String, Object?>{
      'name': 'K1 API Nested',
      'baseUrl': _baseUrl,
      'searchMode': 'api',
      'searchApiConfig': <String, Object?>{
        'request': <String, Object?>{
          'url': '/api/search',
          'method': 'GET',
          'query': <String, Object?>{'kw': '@keyword', 'page': '@page'},
        },
        'listPath': 'data.items',
        'namePath': '.title',
        'sourcePath': '.source',
      },
      'chapterMode': 'api',
      'chapterApiConfig': <String, Object?>{
        'request': <String, Object?>{
          'url': '/api/chapters',
          'method': 'GET',
          'query': <String, Object?>{'source': '@source'},
        },
        'format': 'nested',
        'roadsPath': 'data.roads',
        'roadNamePath': '.name',
        'episodesPath': '.episodes',
        'episodeNamePath': '.name',
        'episodeUrlPath': '.url',
        'episodePage': <String, Object?>{
          'url': '/play',
          'method': postEpisodePage ? 'POST' : 'GET',
          'query': <String, Object?>{'episode': '@episodeUrl'},
        },
      },
    };

Map<String, Object?> _k1ApiPostDelimitedRule() => <String, Object?>{
  'name': 'K1 API POST Delimited',
  'baseUrl': _baseUrl,
  'searchMode': 'api',
  'searchApiConfig': <String, Object?>{
    'request': <String, Object?>{
      'url': '/api/search',
      'method': 'POST',
      'bodyType': 'json',
      'body': <String, Object?>{
        'query': <String, Object?>{'keyword': '{{keyword}}'},
        'tags': <Object?>['{{keyword}}', 7, true],
      },
    },
    'listPath': 'items',
    'namePath': '.name',
    'sourcePath': '.id',
    'sourceTemplate': '/work/@source',
  },
  'chapterMode': 'api',
  'chapterApiConfig': <String, Object?>{
    'request': <String, Object?>{
      'url': '/api/chapters',
      'method': 'POST',
      'bodyType': 'json',
      'body': <String, Object?>{'source': '{{source}}'},
    },
    'format': 'delimited',
    'roadNamesPath': 'roads',
    'roadEpisodesPath': 'episodes',
    'roadSeparator': '||',
    'episodeSeparator': ';;',
    'fieldSeparator': '#',
    'episodePage': <String, Object?>{
      'url': '/play',
      'method': 'GET',
      'query': <String, Object?>{'url': '@episodeUrl'},
    },
  },
};

Map<String, Object?> _k1ApiSearchXPathChapterRule() => <String, Object?>{
  'name': 'K1 API Search XPath Chapter',
  'baseUrl': _baseUrl,
  'searchMode': 'api',
  'searchApiConfig': <String, Object?>{
    'request': <String, Object?>{
      'url': '/api/search',
      'method': 'GET',
      'query': <String, Object?>{'q': '@keyword'},
    },
    'listPath': 'items',
    'namePath': '.name',
    'sourcePath': '.url',
  },
  'chapterMode': 'xpath',
  'chapterRoads': "//div[@class='road']",
  'chapterResult': './a',
};

CompiledStreamRule _compileRule(Map<String, Object?> raw) {
  final entry = const StreamRuleImporter().importPayload(raw).entries.single;
  if (entry.disposition != StreamRuleImportDisposition.added ||
      entry.compiled == null) {
    throw StateError(
      'Invalid test rule: ${entry.diagnostics.map((item) => item.code).join(',')}',
    );
  }
  return entry.compiled!;
}

typedef _Responder =
    FutureOr<StreamRuleHttpResult> Function(StreamRuleTransportRequest request);

final class _FakeTransport implements StreamRuleHttpClient {
  _FakeTransport(this._responder);

  final _Responder _responder;
  final List<StreamRuleTransportRequest> requests =
      <StreamRuleTransportRequest>[];
  final List<StreamRequestCancellation> cancellations =
      <StreamRequestCancellation>[];

  @override
  Future<StreamRuleHttpResult> send(
    StreamRuleTransportRequest request, {
    required StreamRequestCancellation cancellation,
  }) async {
    requests.add(request);
    cancellations.add(cancellation);
    return await _responder(request);
  }
}

final class _FixedMatchIndex implements StreamRuleWorkMatchIndex {
  _FixedMatchIndex(this.index);

  final int? index;
  int calls = 0;

  @override
  int? selectWork(List<StreamRuleSearchItem> candidates) {
    calls += 1;
    return index;
  }
}

StreamRuleHttpResult _ok(
  String body, {
  Map<String, String> headers = const <String, String>{},
  String? finalUri,
}) => StreamRuleHttpResult.success(
  StreamRuleTransportResponse(
    statusCode: 200,
    bodyText: body,
    headers: headers,
    finalUri: finalUri == null ? null : Uri.parse(finalUri),
  ),
);

StreamRuleHttpResult _status(int statusCode) =>
    StreamRuleHttpResult.success(
      StreamRuleTransportResponse(
        statusCode: statusCode,
        bodyText: '<html><body>secret-error-page</body></html>',
      ),
    );

StreamRuleHttpResult _fetchFailure(
  StreamFetchStatus status, {
  int? statusCode,
}) => StreamRuleHttpResult.failure(status, statusCode: statusCode);

_Responder _xpathResponder({
  required String playBody,
  Map<String, String> playHeaders = const <String, String>{},
  String? playFinalUri,
}) => (StreamRuleTransportRequest request) async {
  final path = request.uri.path;
  if (path == '/search') return _ok(_xpathSearchBody);
  if (path == '/work/1' || path == '/work/2') return _ok(_xpathChapterBody);
  if (path == '/play/1' || path == '/play/2' || path == '/play/3') {
    return _ok(playBody, headers: playHeaders, finalUri: playFinalUri);
  }
  return _status(404);
};

_Responder _nestedResponder() => (StreamRuleTransportRequest request) async {
  final path = request.uri.path;
  if (path == '/api/search') {
    return _ok(
      jsonEncode(<String, Object?>{
        'data': <String, Object?>{
          'items': <Object?>[
            <String, Object?>{'title': 'Season A Wrong', 'source': '/work/1'},
            <String, Object?>{'title': 'Season B Right', 'source': '/work/2'},
          ],
        },
      }),
    );
  }
  if (path == '/api/chapters') {
    return _ok(
      jsonEncode(<String, Object?>{
        'data': <String, Object?>{
          'roads': <Object?>[
            <String, Object?>{
              'name': '线路一',
              'episodes': <Object?>[
                <String, Object?>{'name': '第1集', 'url': '/ep/1'},
                <String, Object?>{'name': '第2集', 'url': '/ep/2'},
              ],
            },
            <String, Object?>{
              'name': '线路二',
              'episodes': <Object?>[
                <String, Object?>{'name': '第3集', 'url': '/ep/3'},
              ],
            },
          ],
        },
      }),
    );
  }
  if (path == '/play') return _ok('<video src="/media/3.mp4"></video>');
  return _status(404);
};

_Responder _postDelimitedResponder() => (StreamRuleTransportRequest request) async {
  final path = request.uri.path;
  if (path == '/api/search') {
    return _ok(
      jsonEncode(<String, Object?>{
        'items': <Object?>[
          <String, Object?>{'name': 'Wrong Work', 'id': '1'},
          <String, Object?>{'name': 'Right Work', 'id': '2'},
        ],
      }),
    );
  }
  if (path == '/api/chapters') {
    return _ok(
      jsonEncode(<String, Object?>{
        'roads': '线路甲||线路乙',
        'episodes': '第1集#/ep/1;;第2集#/ep/2||第3集#/ep/3',
      }),
    );
  }
  if (path == '/play') {
    return _ok('<video src="/media/3.mp4?lang=zh&amp;q=1"></video>');
  }
  return _status(404);
};

_Responder _apiSearchXPathChapterResponder() =>
    (StreamRuleTransportRequest request) async {
      final path = request.uri.path;
      if (path == '/api/search') {
        return _ok(
          jsonEncode(<String, Object?>{
            'items': <Object?>[
              <String, Object?>{'name': 'Wrong', 'url': '/work/1'},
              <String, Object?>{'name': 'Right', 'url': '/work/2'},
            ],
          }),
        );
      }
      if (path == '/work/1' || path == '/work/2') {
        return _ok(_xpathChapterBody);
      }
      if (path == '/play/3') {
        return _ok('<source src="/media/3.m3u8" type="application/x-mpegurl">');
      }
      return _status(404);
    };

const String _v1FlatOrigin = 'https://alpha.example.test';
const String _v1FlatWord = '星 海&+';

List<Map<String, Object?>> _v1RealFlatRules() {
  List<Map<String, Object?>> build() {
    final rules = <Map<String, Object?>>[];
    for (var index = 1; index <= 5; index++) {
      final base = '$_v1FlatOrigin/k$index/';
      final rule = <String, Object?>{
        'name': 'S$index',
        'version': '1',
        'api': '10',
        'type': 'anime',
        'baseURL': base,
        'muliSources': true,
        'useWebview': false,
        'useNativePlayer': true,
        'searchURL': '${base}find?q=@keyword',
        'searchList': '//article',
        'searchName': '//a',
        'searchResult': '//a',
        'chapterRoads': '//section',
        'chapterResult': '//a',
        'userAgent': '',
      };
      if (index > 1) {
        rule['searchMode'] = index > 2 ? 'api' : 'xpath';
        rule['chapterMode'] = index > 3 ? 'api' : 'xpath';
      }
      if (index > 2) {
        final searchRequest = <String, Object?>{
          'method': index == 5 ? 'POST' : 'GET',
          'url': '${base}find',
        };
        if (index == 5) {
          searchRequest['bodyType'] = 'json';
          searchRequest['body'] = <String, Object?>{'keyword': '@keyword'};
        } else {
          searchRequest['query'] = <String, Object?>{'q': '@keyword'};
        }
        rule['searchApiConfig'] = <String, Object?>{
          'request': searchRequest,
          'listPath': r'$.list[*]',
          'namePath': r'$.name',
          'sourcePath': r'$.id',
          'sourceTemplate': index == 3 ? '${base}detail/@source' : '',
        };
      }
      if (index > 3) {
        final chapterConfig = <String, Object?>{
          'request': <String, Object?>{
            'method': 'GET',
            'url': '${base}detail/@source',
          },
          'episodePage': <String, Object?>{
            'url': '${base}play/@source/@roadNumber/@episodeUrl',
            'query': <String, Object?>{},
          },
        };
        if (index == 4) {
          chapterConfig.addAll(<String, Object?>{
            'format': 'delimited',
            'roadNamesPath': r'$.data.vod_play_from',
            'roadEpisodesPath': r'$.data.vod_play_url',
            'roadSeparator': r'$$$',
            'episodeSeparator': '#',
            'fieldSeparator': r'$',
          });
        } else {
          chapterConfig.addAll(<String, Object?>{
            'format': 'nested',
            'roadsPath': r'$.roads[*]',
            'roadNamePath': r'$.name',
            'episodesPath': r'$.eps[*]',
            'episodeNamePath': r'$.num',
            'episodeUrlPath': r'$.key',
          });
        }
        rule['chapterApiConfig'] = chapterConfig;
      }
      rules.add(rule);
    }
    return rules;
  }

  return build();
}

_Responder _v1RealResponder() => (StreamRuleTransportRequest request) async {
  final path = request.uri.path;
  if (path == '/k1/find' || path == '/k2/find') {
    if (request.method != 'GET' ||
        request.uri.queryParameters['q'] != _v1FlatWord) {
      return _ok('<?xml version="1.0" encoding="UTF-8"?>\n<results></results>');
    }
    return _ok(
      '<?xml version="1.0" encoding="UTF-8"?>\n<results>\n'
      '<article><a href="detail/101">$_v1FlatWord S1</a></article>\n'
      '<article><a href="detail/201">$_v1FlatWord S2</a></article>\n'
      '</results>',
    );
  }
  if (path == '/k3/find' || path == '/k4/find') {
    if (request.method != 'GET' ||
        request.uri.queryParameters['q'] != _v1FlatWord) {
      return _ok(jsonEncode(<String, Object?>{'list': <Object?>[]}));
    }
    return _ok(
      jsonEncode(<String, Object?>{
        'list': <Object?>[
          <String, Object?>{'id': '101', 'name': '$_v1FlatWord S1'},
          <String, Object?>{'id': '201', 'name': '$_v1FlatWord S2'},
        ],
      }),
    );
  }
  if (path == '/k5/find') {
    if (request.method != 'POST') return _status(405);
    final body = jsonDecode(request.bodyText ?? '{}') as Map<Object?, Object?>;
    final hits = body['keyword'] == _v1FlatWord
        ? <Object?>[
            <String, Object?>{'id': '101', 'name': '$_v1FlatWord S1'},
            <String, Object?>{'id': '201', 'name': '$_v1FlatWord S2'},
          ]
        : <Object?>[];
    return _ok(jsonEncode(<String, Object?>{'list': hits}));
  }
  final detail = RegExp(r'^/k([1-3])/detail/([^/]+)$').firstMatch(path);
  if (detail != null) {
    final index = detail.group(1)!;
    final source = Uri.decodeComponent(detail.group(2)!);
    final links = <int>[1, 2, 3]
        .map(
          (episode) =>
              '<a href="../../k$index/play/$source/1/ep$episode">第$episode集</a>',
        )
        .join();
    return _ok(
      '<!doctype html><html><body><section>$links</section></body></html>',
    );
  }
  final detail4 = RegExp(r'^/k4/detail/([^/]+)$').firstMatch(path);
  if (detail4 != null) {
    if (Uri.decodeComponent(detail4.group(1)!) != '101' ||
        request.method != 'GET') {
      return _status(404);
    }
    return _ok(
      jsonEncode(<String, Object?>{
        'data': <String, Object?>{
          'vod_play_from': r'直连MP4线$$$HLS备用线',
          'vod_play_url':
              r'第1集$mp4-101#第2集$mp4-101#第3集$mp4-101$$$第1集$hls-101#第2集$mp4-101#第3集$mp4-101',
        },
      }),
    );
  }
  final detail5 = RegExp(r'^/k5/detail/([^/]+)$').firstMatch(path);
  if (detail5 != null) {
    if (Uri.decodeComponent(detail5.group(1)!) != '101' ||
        request.method != 'GET') {
      return _status(404);
    }
    return _ok(
      jsonEncode(<String, Object?>{
        'roads': <Object?>[
          <String, Object?>{
            'name': 'HLS主线',
            'eps': <Object?>[
              <String, Object?>{'num': '第1集', 'key': 'hls-101'},
              <String, Object?>{'num': '第2集', 'key': 'mp4-101'},
              <String, Object?>{'num': '第3集', 'key': 'mp4-101'},
            ],
          },
          <String, Object?>{
            'name': 'MP4备用线',
            'eps': <Object?>[
              <String, Object?>{'num': '第1集', 'key': 'mp4-101'},
              <String, Object?>{'num': '第2集', 'key': 'mp4-101'},
              <String, Object?>{'num': '第3集', 'key': 'mp4-101'},
            ],
          },
        ],
      }),
    );
  }
  final play = RegExp(r'^/k([1-5])/play/([^/]+)/([^/]+)/([^/]+)$')
      .firstMatch(path);
  if (play != null) {
    if (request.method != 'GET') return _status(405);
    final token = Uri.decodeComponent(play.group(4)!);
    final src = token == 'hls-101'
        ? '/media/hls/s1e1/media.m3u8'
        : '/media/s1e1.mp4';
    return _ok(
      '<!doctype html><html><body><video src="$src" controls></video></body></html>',
    );
  }
  return _status(404);
};

final class _ResolutionHarness {
  const _ResolutionHarness({
    required this.result,
    required this.transport,
    required this.index,
  });

  final StreamRuleResolutionResult result;
  final _FakeTransport transport;
  final _FixedMatchIndex index;
}

Future<_ResolutionHarness> _resolve({
  required Map<String, Object?> rule,
  required _Responder responder,
  required int? workIndex,
  int roadIndex = 0,
  int episodeIndex = 0,
  Set<String> approvedHosts = _approvedHosts,
  String keyword = 'fixture keyword',
  StreamRequestCancellation? cancellation,
  Duration timeout = const Duration(seconds: 2),
  Duration leaseTtl = const Duration(seconds: 30),
  DateTime Function()? clock,
}) async {
  final compiled = _compileRule(rule);
  final transport = _FakeTransport(responder);
  final index = _FixedMatchIndex(workIndex);
  final resolver = StreamRuleResolver(
    transport: transport,
    approvedHosts: approvedHosts,
    requestTimeout: timeout,
    leaseTtl: leaseTtl,
    clock: clock,
  );
  final result = await resolver.resolve(
    rule: compiled,
    keyword: keyword,
    workMatchIndex: index,
    chapterSelection: StreamRuleChapterSelection(
      roadIndex: roadIndex,
      episodeIndex: episodeIndex,
    ),
    cancellation: cancellation,
  );
  return _ResolutionHarness(
    result: result,
    transport: transport,
    index: index,
  );
}

void main() {
  group('failure pages and challenge handling', () {
    test('rejects non-2xx response pages without leaking body', () async {
      final harness = await _resolve(
        rule: _k1XPathRule(),
        responder: (request) => _status(503),
        workIndex: 0,
      );

      final result = harness.result;
      expect(result.ok, isFalse);
      expect(result.status, StreamRuleResolutionStatus.httpError);
      expect(result.httpStatusCode, 503);
      expect(result.lease, isNull);
      expect(result.safeMessage, StreamRuleResolutionStatus.httpError.safeMessage);
      expect(result.toString().contains('secret-error-page'), isFalse);
      expect(harness.transport.requests, hasLength(1));
      expect(harness.index.calls, 0);
    });

    test('preserves R2 transport error enum and status code', () async {
      final harness = await _resolve(
        rule: _k1XPathRule(),
        responder: (request) =>
            _fetchFailure(StreamFetchStatus.httpError, statusCode: 502),
        workIndex: 0,
      );

      expect(harness.result.status, StreamRuleResolutionStatus.httpError);
      expect(harness.result.fetchStatus, StreamFetchStatus.httpError);
      expect(harness.result.httpStatusCode, 502);
      expect(harness.result.lease, isNull);
    });

    test('maps transport timeout failure to timeout status', () async {
      final harness = await _resolve(
        rule: _k1XPathRule(),
        responder: (request) => _fetchFailure(StreamFetchStatus.timeout),
        workIndex: 0,
      );

      expect(harness.result.status, StreamRuleResolutionStatus.timeout);
      expect(harness.result.fetchStatus, StreamFetchStatus.timeout);
      expect(harness.result.lease, isNull);
    });

    test('detects challenge page on search response', () async {
      final harness = await _resolve(
        rule: _k1XPathRule(),
        responder: (request) => _ok('<html>Just a moment...</html>'),
        workIndex: 0,
      );

      expect(harness.result.status, StreamRuleResolutionStatus.challengeDetected);
      expect(harness.result.diagnosticCode, 'challenge_detected');
      expect(harness.result.lease, isNull);
      expect(harness.transport.requests, hasLength(1));
    });

    test('detects challenge header on static play page', () async {
      final harness = await _resolve(
        rule: _k1XPathRule(),
        responder: _xpathResponder(
          playBody: '<video src="/media/3.mp4"></video>',
          playHeaders: const <String, String>{'cf-mitigated': 'challenge'},
        ),
        workIndex: 1,
        roadIndex: 1,
      );

      expect(harness.result.status, StreamRuleResolutionStatus.challengeDetected);
      expect(harness.result.lease, isNull);
      expect(harness.transport.requests, hasLength(3));
    });
  });

  group('selection discipline', () {
    test('rejects empty search results without calling matcher', () async {
      final harness = await _resolve(
        rule: _k1XPathRule(),
        responder: (request) => _ok('<root></root>'),
        workIndex: 0,
      );

      expect(harness.result.status, StreamRuleResolutionStatus.noWorkMatch);
      expect(harness.index.calls, 0);
      expect(harness.transport.requests, hasLength(1));
    });

    test('never falls back to first result when matcher misses', () async {
      for (final selected in <int?>[null, -1, 2, 99]) {
        final harness = await _resolve(
          rule: _k1XPathRule(),
          responder: _xpathResponder(
            playBody: '<video src="/media/3.mp4"></video>',
          ),
          workIndex: selected,
        );
        expect(
          harness.result.status,
          StreamRuleResolutionStatus.noWorkMatch,
          reason: 'selected=$selected',
        );
        expect(harness.result.lease, isNull);
        expect(harness.transport.requests, hasLength(1));
      }
    });

    test('rejects empty chapter roads and invalid explicit indices', () async {
      final empty = await _resolve(
        rule: _k1XPathRule(),
        responder: (request) {
          if (request.uri.path == '/search') return _ok(_xpathSearchBody);
          return _ok('<root></root>');
        },
        workIndex: 1,
      );
      expect(empty.result.status, StreamRuleResolutionStatus.noChapters);
      expect(empty.result.lease, isNull);
      expect(empty.transport.requests, hasLength(2));

      final emptyRoad = await _resolve(
        rule: _k1XPathRule(),
        responder: (request) {
          if (request.uri.path == '/search') return _ok(_xpathSearchBody);
          return _ok('<root><div class="road" data-road="空线路"></div></root>');
        },
        workIndex: 1,
      );
      expect(emptyRoad.result.status, StreamRuleResolutionStatus.invalidSelection);
      expect(emptyRoad.transport.requests, hasLength(2));

      for (final selection in <(int, int)>[(-1, 0), (0, -1), (2, 0), (1, 1)]) {
        final invalid = await _resolve(
          rule: _k1XPathRule(),
          responder: _xpathResponder(
            playBody: '<video src="/media/3.mp4"></video>',
          ),
          workIndex: 1,
          roadIndex: selection.$1,
          episodeIndex: selection.$2,
        );
        expect(
          invalid.result.status,
          StreamRuleResolutionStatus.invalidSelection,
          reason: 'selection=$selection',
        );
        expect(invalid.result.lease, isNull);
        expect(invalid.transport.requests, hasLength(2));
      }
    });

    test('selects matched season and explicit road/chapter instead of first', () async {
      final harness = await _resolve(
        rule: _k1XPathRule(),
        responder: _xpathResponder(
          playBody:
              '<video controls><source src="/media/3.m3u8" type="application/x-mpegurl"></video>',
        ),
        workIndex: 1,
        roadIndex: 1,
        episodeIndex: 0,
        keyword: 'a b&c=中文',
      );

      expect(harness.result.ok, isTrue);
      expect(harness.result.status, StreamRuleResolutionStatus.ok);
      expect(harness.index.calls, 1);
      expect(harness.transport.requests, hasLength(3));

      final search = harness.transport.requests[0];
      expect(search.stage, StreamRuleStageKind.search);
      expect(search.method, 'GET');
      expect(search.uri.path, '/search');
      expect(search.uri.queryParameters['q'], 'a b&c=中文');
      expect(search.uri.queryParameters.keys.toList(), <String>['q']);
      expect(search.uri.hasFragment, isFalse);
      expect(search.headers['User-Agent'], 'VelaFixture/1.0');
      expect(search.headers.keys.any((name) {
        final lower = name.toLowerCase();
        return lower == 'authorization' || lower == 'cookie';
      }), isFalse);

      final chapter = harness.transport.requests[1];
      expect(chapter.stage, StreamRuleStageKind.chapter);
      expect(chapter.uri.toString(), 'https://alpha.example.test/work/2');

      final page = harness.transport.requests[2];
      expect(page.stage, StreamRuleStageKind.play);
      expect(page.method, 'GET');
      expect(page.uri.toString(), 'https://alpha.example.test/play/3');
      expect(page.headers['User-Agent'], 'VelaFixture/1.0');

      final lease = harness.result.lease!;
      expect(lease.workName, 'Season 2 Right');
      expect(lease.roadName, '线路二');
      expect(lease.chapterName, '第3集');
      final consumption = lease.consume();
      expect(consumption.status, StreamMediaLeaseConsumeStatus.granted);
      expect(consumption.grant!.mediaUri.toString(),
          'https://alpha.example.test/media/3.m3u8');
      expect(consumption.grant!.kind, StreamMediaKind.hls);
      final second = lease.consume();
      expect(second.status, StreamMediaLeaseConsumeStatus.alreadyConsumed);
      expect(second.grant, isNull);
    });
  });

  group('K1 flat rule shapes and template encoding', () {
    test('resolves API nested GET chapters and episode page template', () async {
      final harness = await _resolve(
        rule: _k1ApiNestedRule(),
        responder: _nestedResponder(),
        workIndex: 1,
        roadIndex: 1,
        episodeIndex: 0,
        keyword: 'nested keyword',
      );

      expect(harness.result.ok, isTrue);
      expect(harness.transport.requests, hasLength(3));
      final search = harness.transport.requests[0];
      expect(search.uri.queryParameters['kw'], 'nested keyword');
      expect(search.uri.queryParameters['page'], '1');
      final chapter = harness.transport.requests[1];
      expect(chapter.uri.path, '/api/chapters');
      expect(chapter.uri.queryParameters['source'], '/work/2');
      final page = harness.transport.requests[2];
      expect(page.uri.path, '/play');
      expect(page.uri.queryParameters['episode'], '/ep/3');

      final grant = harness.result.lease!.consume().grant!;
      expect(grant.mediaUri.toString(),
          'https://alpha.example.test/media/3.mp4');
      expect(grant.kind, StreamMediaKind.mp4);
      expect(grant.roadName, '线路二');
      expect(grant.chapterName, '第3集');
    });

    test('resolves API nested with POST episode page request', () async {
      final harness = await _resolve(
        rule: _k1ApiNestedRule(postEpisodePage: true),
        responder: _nestedResponder(),
        workIndex: 1,
        roadIndex: 1,
        episodeIndex: 0,
      );

      expect(harness.result.ok, isTrue);
      final page = harness.transport.requests[2];
      expect(page.method, 'POST');
      expect(page.uri.path, '/play');
      expect(page.uri.queryParameters['episode'], '/ep/3');
      expect(page.body, isNull);
      final grant = harness.result.lease!.consume().grant!;
      expect(grant.kind, StreamMediaKind.mp4);
    });

    test('resolves API POST search, delimited chapters, and entity decoding', () async {
      const keyword = 'x&y=1 "引号" 100%';
      final harness = await _resolve(
        rule: _k1ApiPostDelimitedRule(),
        responder: _postDelimitedResponder(),
        workIndex: 1,
        roadIndex: 1,
        episodeIndex: 0,
        keyword: keyword,
      );

      expect(harness.result.ok, isTrue);
      expect(harness.transport.requests, hasLength(3));

      final search = harness.transport.requests[0];
      expect(search.method, 'POST');
      expect(search.uri.path, '/api/search');
      expect(search.uri.toString().contains('keyword'), isFalse);
      expect(search.headers['Content-Type'], contains('application/json'));
      final searchBody = jsonDecode(search.bodyText!) as Map<Object?, Object?>;
      expect(searchBody, <String, Object?>{
        'query': <String, Object?>{'keyword': keyword},
        'tags': <Object?>[keyword, 7, true],
      });

      final chapter = harness.transport.requests[1];
      expect(chapter.method, 'POST');
      final chapterBody = jsonDecode(chapter.bodyText!) as Map<Object?, Object?>;
      expect(chapterBody, <String, Object?>{'source': '2'});

      final page = harness.transport.requests[2];
      expect(page.method, 'GET');
      expect(page.uri.queryParameters['url'], '/ep/3');

      final lease = harness.result.lease!;
      expect(lease.workName, 'Right Work');
      expect(lease.roadName, '线路乙');
      expect(lease.chapterName, '第3集');
      final grant = lease.consume().grant!;
      expect(grant.kind, StreamMediaKind.mp4);
      expect(grant.mediaUri.path, '/media/3.mp4');
      expect(grant.mediaUri.queryParameters['lang'], 'zh');
      expect(grant.mediaUri.queryParameters['q'], '1');
    });

    test('resolves API search with XPath chapter stage', () async {
      final harness = await _resolve(
        rule: _k1ApiSearchXPathChapterRule(),
        responder: _apiSearchXPathChapterResponder(),
        workIndex: 1,
        roadIndex: 1,
        episodeIndex: 0,
        keyword: 'mixed mode',
      );

      expect(harness.result.ok, isTrue);
      expect(harness.transport.requests, hasLength(3));
      expect(harness.transport.requests[1].uri.toString(),
          'https://alpha.example.test/work/2');
      expect(harness.transport.requests[2].uri.toString(),
          'https://alpha.example.test/play/3');
      final grant = harness.result.lease!.consume().grant!;
      expect(grant.kind, StreamMediaKind.hls);
      expect(grant.mediaUri.path, '/media/3.m3u8');
    });

    test('encodes keyword template variables without parameter injection', () async {
      const keyword = 'a b&c=d?e#f%20中文';
      final harness = await _resolve(
        rule: _k1XPathRule(),
        responder: _xpathResponder(
          playBody: '<video src="/media/3.mp4"></video>',
        ),
        workIndex: 0,
        roadIndex: 0,
        episodeIndex: 0,
        keyword: keyword,
      );

      expect(harness.result.ok, isTrue);
      final search = harness.transport.requests[0];
      expect(search.uri.queryParameters['q'], keyword);
      expect(search.uri.queryParameters.keys.toList(), <String>['q']);
      expect(search.uri.hasFragment, isFalse);
      expect(search.uri.query.contains(' '), isFalse);
    });
  });

  group('static media safety and approved domains', () {
    test('ignores scripts and arbitrary text addresses', () async {
      for (final body in <String>[
        '''<script>var markup = '<video src="https://alpha.example.test/evil.mp4"></video>';</script>''',
        'Plain text https://alpha.example.test/text.mp4 and /media/3.m3u8',
        '<style>.x{background:url(https://alpha.example.test/bg.mp4)}</style>',
        '<!-- <video src="https://alpha.example.test/comment.mp4"></video> -->',
      ]) {
        final harness = await _resolve(
          rule: _k1XPathRule(),
          responder: _xpathResponder(playBody: body),
          workIndex: 0,
        );
        expect(
          harness.result.status,
          StreamRuleResolutionStatus.noMedia,
          reason: body,
        );
        expect(harness.result.lease, isNull);
      }
    });

    test('rejects unsafe, unapproved, insecure, secret, or non-media URLs', () async {
      final cases = <String, StreamRuleResolutionStatus>{
        '<video src="javascript:alert(1)"></video>':
            StreamRuleResolutionStatus.unsafeMedia,
        '<video src="https://127.0.0.1/a.mp4"></video>':
            StreamRuleResolutionStatus.unsafeMedia,
        '<video src="http://127.0.0.1/a.mp4"></video>':
            StreamRuleResolutionStatus.unsafeMedia,
        '<video src="https://alpha.example.test/a.mp4?token=secret-value"></video>':
            StreamRuleResolutionStatus.unsafeMedia,
        '<video src="https://alpha.example.test/a.jpg"></video>':
            StreamRuleResolutionStatus.noMedia,
        '<video src="//127.0.0.1/a.mp4"></video>':
            StreamRuleResolutionStatus.unsafeMedia,
        '<video src="file:///tmp/a.mp4"></video>':
            StreamRuleResolutionStatus.unsafeMedia,
      };
      for (final entry in cases.entries) {
        final harness = await _resolve(
          rule: _k1XPathRule(),
          responder: _xpathResponder(playBody: entry.key),
          workIndex: 0,
        );
        expect(
          harness.result.status,
          entry.value,
          reason: entry.key,
        );
        expect(harness.result.lease, isNull);
      }
    });

    test('accepts later valid static source after invalid candidate', () async {
      final harness = await _resolve(
        rule: _k1XPathRule(),
        responder: _xpathResponder(
          playBody:
              '<video src="javascript:alert(1)"></video><source src="/ok.m3u8" type="application/x-mpegurl">',
        ),
        workIndex: 0,
      );

      expect(harness.result.ok, isTrue);
      final grant = harness.result.lease!.consume().grant!;
      expect(grant.kind, StreamMediaKind.hls);
      expect(grant.mediaUri.toString(),
          'https://alpha.example.test/ok.m3u8');
    });

    test('rejects unsafe redirect final URI for relative media', () async {
      final harness = await _resolve(
        rule: _k1XPathRule(),
        responder: _xpathResponder(
          playBody: '<video src="/media/3.mp4"></video>',
          playFinalUri: 'https://evil.example.test/play/3',
        ),
        workIndex: 0,
      );

      expect(harness.result.status, StreamRuleResolutionStatus.unsafeMedia);
      expect(harness.result.lease, isNull);
    });

    test('allows approved CDN media host and sends no credentials', () async {
      final harness = await _resolve(
        rule: _k1XPathRule(),
        responder: _xpathResponder(
          playBody:
              '<source src="https://cdn.example.test/media/3.m3u8" type="application/x-mpegurl">',
        ),
        workIndex: 1,
        roadIndex: 1,
      );

      expect(harness.result.ok, isTrue);
      final grant = harness.result.lease!.consume().grant!;
      expect(grant.mediaUri.host, 'cdn.example.test');
      for (final request in harness.transport.requests) {
        expect(request.uri.host, 'alpha.example.test');
        for (final name in request.headers.keys) {
          final lower = name.toLowerCase();
          expect(lower == 'authorization' || lower == 'cookie', isFalse);
        }
      }
    });

    test('rejects outbound request when host is not approved', () async {
      final harness = await _resolve(
        rule: _k1XPathRule(),
        responder: _xpathResponder(
          playBody: '<video src="/media/3.mp4"></video>',
        ),
        workIndex: 0,
        approvedHosts: const <String>{'other.example.test'},
      );

      expect(harness.result.status, StreamRuleResolutionStatus.transportFailure);
      expect(harness.result.fetchStatus, StreamFetchStatus.hostNotAllowed);
      expect(harness.result.lease, isNull);
      expect(harness.transport.requests, isEmpty);
    });

    test('forwards transport host rejection without calling further stages', () async {
      final harness = await _resolve(
        rule: _k1XPathRule(),
        responder: (request) => _fetchFailure(StreamFetchStatus.hostNotAllowed),
        workIndex: 0,
      );

      expect(harness.result.status, StreamRuleResolutionStatus.transportFailure);
      expect(harness.result.fetchStatus, StreamFetchStatus.hostNotAllowed);
      expect(harness.result.safeMessage, StreamFetchStatus.hostNotAllowed.safeMessage);
      expect(harness.transport.requests, hasLength(1));
    });
  });

  group('real V1 flat five inputs and paired declared paths', () {
    test('resolves all five V1 flat rules with paired declarations', () async {
      final rawRules = _v1RealFlatRules();
      final batch = const StreamRuleImporter().importPayload(rawRules);
      expect(batch.entries, hasLength(5));
      expect(
        batch.entries.map((entry) => entry.disposition),
        everyElement(StreamRuleImportDisposition.added),
      );
      for (var index = 0; index < 5; index++) {
        final compiled = batch.entries[index].compiled!;
        final payload = compiled.document.payload;
        final base = '$_v1FlatOrigin/k${index + 1}/';
        expect(compiled.baseUri.toString(), base);
        expect(payload['searchURL'], '${base}find?q=@keyword');
        expect(payload['chapterRoads'], '//section');
        expect(payload['chapterResult'], '//a');
        if (index >= 2) {
          final searchConfig = payload['searchApiConfig']! as Map;
          final request = searchConfig['request']! as Map;
          expect(request['url'], '${base}find');
          expect(
            compiled.stages[StreamRuleStageKind.search]!.requestFormat,
            StreamRuleRequestFormat.api,
          );
        } else {
          expect(
            compiled.stages[StreamRuleStageKind.search]!.requestFormat,
            StreamRuleRequestFormat.xpath,
          );
        }
        if (index >= 3) {
          final chapterConfig = payload['chapterApiConfig']! as Map;
          expect(
            (chapterConfig['request']! as Map)['url'],
            '${base}detail/@source',
          );
          expect(
            (chapterConfig['episodePage']! as Map)['url'],
            '${base}play/@source/@roadNumber/@episodeUrl',
          );
          expect(
            compiled.stages[StreamRuleStageKind.chapter]!
                .chapterConfig!
                .layout,
            index == 3
                ? StreamRuleChapterLayout.apiDelimited
                : StreamRuleChapterLayout.apiNested,
          );
        }
      }

      final cases = <
        ({
          int rule,
          int? work,
          int road,
          int episode,
          List<String> paths,
          String mediaPath,
          StreamMediaKind kind,
          String workName,
          String roadName,
          String chapterName,
        })
      >[
        (
          rule: 0,
          work: 1,
          road: 0,
          episode: 1,
          paths: <String>['/k1/find', '/k1/detail/201', '/k1/play/201/1/ep2'],
          mediaPath: '/media/s1e1.mp4',
          kind: StreamMediaKind.mp4,
          workName: '星 海&+ S2',
          roadName: '线路 1',
          chapterName: '第2集',
        ),
        (
          rule: 1,
          work: 0,
          road: 0,
          episode: 0,
          paths: <String>['/k2/find', '/k2/detail/101', '/k2/play/101/1/ep1'],
          mediaPath: '/media/s1e1.mp4',
          kind: StreamMediaKind.mp4,
          workName: '星 海&+ S1',
          roadName: '线路 1',
          chapterName: '第1集',
        ),
        (
          rule: 2,
          work: 0,
          road: 0,
          episode: 2,
          paths: <String>['/k3/find', '/k3/detail/101', '/k3/play/101/1/ep3'],
          mediaPath: '/media/s1e1.mp4',
          kind: StreamMediaKind.mp4,
          workName: '星 海&+ S1',
          roadName: '线路 1',
          chapterName: '第3集',
        ),
        (
          rule: 3,
          work: 0,
          road: 1,
          episode: 0,
          paths: <String>[
            '/k4/find',
            '/k4/detail/101',
            '/k4/play/101/2/hls-101',
          ],
          mediaPath: '/media/hls/s1e1/media.m3u8',
          kind: StreamMediaKind.hls,
          workName: '星 海&+ S1',
          roadName: 'HLS备用线',
          chapterName: '第1集',
        ),
        (
          rule: 3,
          work: 0,
          road: 0,
          episode: 1,
          paths: <String>[
            '/k4/find',
            '/k4/detail/101',
            '/k4/play/101/1/mp4-101',
          ],
          mediaPath: '/media/s1e1.mp4',
          kind: StreamMediaKind.mp4,
          workName: '星 海&+ S1',
          roadName: '直连MP4线',
          chapterName: '第2集',
        ),
        (
          rule: 4,
          work: 0,
          road: 0,
          episode: 0,
          paths: <String>[
            '/k5/find',
            '/k5/detail/101',
            '/k5/play/101/1/hls-101',
          ],
          mediaPath: '/media/hls/s1e1/media.m3u8',
          kind: StreamMediaKind.hls,
          workName: '星 海&+ S1',
          roadName: 'HLS主线',
          chapterName: '第1集',
        ),
        (
          rule: 4,
          work: 0,
          road: 1,
          episode: 1,
          paths: <String>[
            '/k5/find',
            '/k5/detail/101',
            '/k5/play/101/2/mp4-101',
          ],
          mediaPath: '/media/s1e1.mp4',
          kind: StreamMediaKind.mp4,
          workName: '星 海&+ S1',
          roadName: 'MP4备用线',
          chapterName: '第2集',
        ),
      ];

      for (final testCase in cases) {
        final harness = await _resolve(
          rule: rawRules[testCase.rule],
          responder: _v1RealResponder(),
          workIndex: testCase.work,
          roadIndex: testCase.road,
          episodeIndex: testCase.episode,
          keyword: _v1FlatWord,
        );
        expect(
          harness.result.ok,
          isTrue,
          reason: 'rule=${testCase.rule} status=${harness.result.status}',
        );
        expect(harness.transport.requests, hasLength(3));
        final search = harness.transport.requests[0];
        final chapter = harness.transport.requests[1];
        final page = harness.transport.requests[2];
        expect(
          <String>[
            search.uri.path,
            chapter.uri.path,
            page.uri.path,
          ],
          testCase.paths,
        );
        expect(chapter.method, 'GET');
        expect(page.method, 'GET');
        if (testCase.rule == 4) {
          expect(search.method, 'POST');
          expect(search.headers['Content-Type'], contains('application/json'));
          final body =
              jsonDecode(search.bodyText!) as Map<Object?, Object?>;
          expect(body['keyword'], _v1FlatWord);
        } else {
          expect(search.method, 'GET');
          expect(search.uri.queryParameters['q'], _v1FlatWord);
        }
        for (final request in harness.transport.requests) {
          for (final name in request.headers.keys) {
            final lower = name.toLowerCase();
            expect(lower == 'authorization' || lower == 'cookie', isFalse);
          }
        }
        final lease = harness.result.lease!;
        expect(lease.workName, testCase.workName);
        expect(lease.roadName, testCase.roadName);
        expect(lease.chapterName, testCase.chapterName);
        final consumption = lease.consume();
        expect(consumption.grant!.mediaUri.toString(),
            '$_v1FlatOrigin${testCase.mediaPath}');
        expect(consumption.grant!.kind, testCase.kind);
      }
    });

    test('rejects dangerous doctype/entity and script-only doctype pages', () async {
      final dangerousChapter = await _resolve(
        rule: _k1XPathRule(),
        responder: (request) {
          if (request.uri.path == '/search') return _ok(_xpathSearchBody);
          return _ok(
            '<!DOCTYPE foo [<!ENTITY xxe SYSTEM "https://alpha.example.test/x">]>'
            '<root><div class="road" data-road="线路一"><a href="/play/1">第1集</a></div></root>',
          );
        },
        workIndex: 0,
      );
      expect(
        dangerousChapter.result.status,
        StreamRuleResolutionStatus.parseFailed,
      );
      expect(dangerousChapter.result.diagnosticCode, 'external_entity_rejected');
      expect(dangerousChapter.result.lease, isNull);
      expect(dangerousChapter.transport.requests, hasLength(2));

      final scriptOnly = await _resolve(
        rule: _k1XPathRule(),
        responder: _xpathResponder(
          playBody:
              '<!doctype html><html><body><script>var u = \'<video src="/media/3.mp4"></video>\';</script>'
              '<p>https://alpha.example.test/x.mp4</p></body></html>',
        ),
        workIndex: 0,
      );
      expect(scriptOnly.result.status, StreamRuleResolutionStatus.noMedia);
      expect(scriptOnly.result.lease, isNull);

      final doctypeChallenge = await _resolve(
        rule: _k1XPathRule(),
        responder: _xpathResponder(
          playBody:
              '<!doctype html><html><body>Just a moment...</body></html>',
        ),
        workIndex: 0,
      );
      expect(
        doctypeChallenge.result.status,
        StreamRuleResolutionStatus.challengeDetected,
      );
      expect(doctypeChallenge.result.lease, isNull);
    });
  });

  group('timeout, cancellation, and one-shot lease lifecycle', () {
    test('discards late transport response after timeout', () async {
      final completer = Completer<StreamRuleHttpResult>();
      final compiled = _compileRule(_k1XPathRule());
      final transport = _FakeTransport((request) => completer.future);
      final resolver = StreamRuleResolver(
        transport: transport,
        approvedHosts: _approvedHosts,
        requestTimeout: const Duration(milliseconds: 20),
      );
      final result = await resolver.resolve(
        rule: compiled,
        keyword: 'late',
        workMatchIndex: _FixedMatchIndex(0),
        chapterSelection: const StreamRuleChapterSelection(
          roadIndex: 0,
          episodeIndex: 0,
        ),
      );

      expect(result.status, StreamRuleResolutionStatus.timeout);
      expect(result.fetchStatus, StreamFetchStatus.timeout);
      expect(transport.requests, hasLength(1));
      expect(transport.cancellations.single.isCancelled, isTrue);

      completer.complete(_ok(_xpathSearchBody));
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(result.status, StreamRuleResolutionStatus.timeout);
      expect(result.lease, isNull);
    });

    test('cancels in-flight request and ignores late completion', () async {
      final completer = Completer<StreamRuleHttpResult>();
      final compiled = _compileRule(_k1XPathRule());
      final transport = _FakeTransport((request) => completer.future);
      final resolver = StreamRuleResolver(
        transport: transport,
        approvedHosts: _approvedHosts,
        requestTimeout: const Duration(seconds: 2),
      );
      final cancellation = StreamRequestCancellation();
      final future = resolver.resolve(
        rule: compiled,
        keyword: 'cancel',
        workMatchIndex: _FixedMatchIndex(0),
        chapterSelection: const StreamRuleChapterSelection(
          roadIndex: 0,
          episodeIndex: 0,
        ),
        cancellation: cancellation,
      );
      await Future<void>.delayed(Duration.zero);
      cancellation.cancel();
      final result = await future;

      expect(result.status, StreamRuleResolutionStatus.cancelled);
      expect(result.fetchStatus, StreamFetchStatus.cancelled);
      expect(transport.requests, hasLength(1));
      expect(transport.cancellations.single.isCancelled, isTrue);

      completer.complete(_ok(_xpathSearchBody));
      await Future<void>.delayed(Duration.zero);
      expect(result.status, StreamRuleResolutionStatus.cancelled);
    });

    test('pre-cancelled token stops before any transport call', () async {
      final cancellation = StreamRequestCancellation()..cancel();
      final harness = await _resolve(
        rule: _k1XPathRule(),
        responder: _xpathResponder(
          playBody: '<video src="/media/3.mp4"></video>',
        ),
        workIndex: 0,
        cancellation: cancellation,
      );

      expect(harness.result.status, StreamRuleResolutionStatus.cancelled);
      expect(harness.result.fetchStatus, StreamFetchStatus.cancelled);
      expect(harness.transport.requests, isEmpty);
      expect(harness.index.calls, 0);
    });

    test('lease expires and cannot be consumed late', () async {
      var now = DateTime.utc(2026, 1, 1, 12);
      final responder = _xpathResponder(
        playBody: '<video src="/media/3.m3u8"></video>',
      );
      final first = await _resolve(
        rule: _k1XPathRule(),
        responder: responder,
        workIndex: 1,
        roadIndex: 1,
        clock: () => now,
        leaseTtl: const Duration(seconds: 30),
      );
      final second = await _resolve(
        rule: _k1XPathRule(),
        responder: responder,
        workIndex: 1,
        roadIndex: 1,
        clock: () => now,
        leaseTtl: const Duration(seconds: 30),
      );
      final firstLease = first.result.lease!;
      final secondLease = second.result.lease!;

      expect(firstLease.expiresAt, now.add(const Duration(seconds: 30)));
      final granted = firstLease.consume();
      expect(granted.status, StreamMediaLeaseConsumeStatus.granted);
      expect(granted.grant, isNotNull);
      expect(firstLease.consume().status,
          StreamMediaLeaseConsumeStatus.alreadyConsumed);

      now = now.add(const Duration(seconds: 31));
      expect(secondLease.isExpired, isTrue);
      final late = secondLease.consume();
      expect(late.status, StreamMediaLeaseConsumeStatus.expired);
      expect(late.grant, isNull);
    });

    test('allows regular http rule source on a non-default port', () async {
      final rule = _k1XPathRule()
        ..['baseUrl'] = 'http://alpha.example.test:8080';
      final harness = await _resolve(
        rule: rule,
        responder: _xpathResponder(
          playBody: '<video src="/media/3.mp4"></video>',
        ),
        workIndex: 0,
      );
      expect(harness.result.ok, isTrue);
      expect(
        harness.result.lease!.consume().grant!.mediaUri.toString(),
        'http://alpha.example.test:8080/media/3.mp4',
      );
      expect(
        harness.transport.requests.every(
          (request) =>
              request.uri.scheme == 'http' && request.uri.port == 8080,
        ),
        isTrue,
      );
    });

    test('accepts webview rules with static media and rejects incomplete rules before transport', () async {
      final webview = await _resolve(
        rule: _k1XPathRule()..['useWebview'] = true,
        responder: _xpathResponder(
          playBody: '<video src="/media/3.mp4"></video>',
        ),
        workIndex: 0,
      );
      expect(webview.result.ok, isTrue);
      expect(webview.transport.requests, hasLength(3));
      expect(
        webview.result.lease!.consume().grant!.mediaUri.toString(),
        '$_baseUrl/media/3.mp4',
      );

      final incompleteRule = <String, Object?>{
        'name': 'Missing Chapter Stage',
        'baseUrl': _baseUrl,
        'search': <String, Object?>{
          'url': '$_baseUrl/search?q={keyword}',
          'list': "//li[@class='hit']",
          'name': ".//span[@class='name']/text()",
          'result': ".//a/@href",
        },
      };
      final incomplete = await _resolve(
        rule: incompleteRule,
        responder: _xpathResponder(
          playBody: '<video src="/media/3.mp4"></video>',
        ),
        workIndex: 0,
      );
      expect(incomplete.result.status, StreamRuleResolutionStatus.invalidRule);
      expect(incomplete.transport.requests, isEmpty);
    });
  });

  group('Wave A static media extraction and cross-site public CDN', () {
    test('extracts iframe url parameters and escaped JSON media literals', () async {
      final iframe = await _resolve(
        rule: _k1XPathRule(),
        responder: _xpathResponder(
          playBody:
              '<html><body><iframe src="/embed?url=https%3A%2F%2Fother-cdn.example.test%2Fvideo%2Fep1.m3u8"></iframe></body></html>',
        ),
        workIndex: 0,
      );
      expect(iframe.result.ok, isTrue);
      final iframeGrant = iframe.result.lease!.consume().grant!;
      expect(
        iframeGrant.mediaUri.toString(),
        'https://other-cdn.example.test/video/ep1.m3u8',
      );
      expect(iframeGrant.kind, StreamMediaKind.hls);

      final escaped = await _resolve(
        rule: _k1XPathRule(),
        responder: _xpathResponder(
          playBody: r'''<html><body><div data-json="{&quot;url&quot;:&quot;https:\/\/other-cdn.example.test\/video\/ep2.mp4&quot;}"></div></body></html>''',
        ),
        workIndex: 0,
      );
      expect(escaped.result.ok, isTrue);
      final escapedGrant = escaped.result.lease!.consume().grant!;
      expect(
        escapedGrant.mediaUri.toString(),
        'https://other-cdn.example.test/video/ep2.mp4',
      );
      expect(escapedGrant.kind, StreamMediaKind.mp4);
    });

    test('allows cross-site public HTTPS CDN media with safe Referer and UA', () async {
      final rule = _k1XPathRule()
        ..['referer'] = 'https://alpha.example.test/play-page'
        ..['userAgent'] = 'VelaFixture/1.0';
      final harness = await _resolve(
        rule: rule,
        responder: _xpathResponder(
          playBody:
              '<video src="https://other-cdn.example.test/media/3.mp4"></video>',
        ),
        workIndex: 0,
      );
      expect(harness.result.ok, isTrue);
      final grant = harness.result.lease!.consume().grant!;
      expect(grant.mediaUri.host, 'other-cdn.example.test');
      expect(grant.headers['Referer'], 'https://alpha.example.test/play-page');
      expect(grant.headers['User-Agent'], 'VelaFixture/1.0');
      for (final name in grant.headers.keys) {
        final lower = name.toLowerCase();
        expect(lower, isNot(contains('cookie')));
        expect(lower, isNot(contains('authorization')));
      }
      for (final request in harness.transport.requests) {
        expect(request.uri.host, 'alpha.example.test');
      }

      for (final body in <String>[
        '<video src="https://127.0.0.1/media/3.mp4"></video>',
        '<video src="https://10.0.0.1/media/3.mp4"></video>',
        '<video src="http://127.0.0.1/media/3.mp4"></video>',
        '<video src="file:///tmp/a.mp4"></video>',
        '<video src="javascript:alert(1)"></video>',
      ]) {
        final rejected = await _resolve(
          rule: _k1XPathRule(),
          responder: _xpathResponder(playBody: body),
          workIndex: 0,
        );
        expect(
          rejected.result.status,
          StreamRuleResolutionStatus.unsafeMedia,
          reason: body,
        );
      }
      for (final body in <String>[
        '<video src="http://other-cdn.example.test/media/3.mp4"></video>',
        '<video src="https://other-cdn.example.test:8443/media/3.mp4"></video>',
      ]) {
        final accepted = await _resolve(
          rule: _k1XPathRule(),
          responder: _xpathResponder(playBody: body),
          workIndex: 0,
        );
        expect(accepted.result.ok, isTrue, reason: body);
        expect(accepted.result.lease!.consume().grant, isNotNull);
      }
    });
  });

  group('R2 transport bridge', () {
    test('delegates to R2 transport and preserves failure enum', () async {
      final transport = StreamTransport(
        allowedHosts: const <String>{'alpha.example.test'},
      );
      addTearDown(transport.close);
      final client = StreamTransportRuleHttpClient(transport);
      final result = await client.send(
        StreamRuleTransportRequest(
          stage: StreamRuleStageKind.search,
          format: StreamRuleRequestFormat.xpath,
          method: 'GET',
          uri: Uri.parse('https://other.example.test/search'),
          headers: const <String, String>{},
        ),
        cancellation: StreamRequestCancellation(),
      );

      expect(result.ok, isFalse);
      expect(result.status, StreamFetchStatus.hostNotAllowed);
      expect(result.response, isNull);
    });

    test('rejects unsupported methods before transport', () async {
      final transport = StreamTransport(
        allowedHosts: const <String>{'alpha.example.test'},
      );
      addTearDown(transport.close);
      final client = StreamTransportRuleHttpClient(transport);
      final result = await client.send(
        StreamRuleTransportRequest(
          stage: StreamRuleStageKind.search,
          format: StreamRuleRequestFormat.api,
          method: 'PATCH',
          uri: Uri.parse('https://alpha.example.test/api/search'),
          headers: const <String, String>{},
        ),
        cancellation: StreamRequestCancellation(),
      );

      expect(result.ok, isFalse);
      expect(result.status, StreamFetchStatus.invalidRequest);
    });
  });

  group('Preloaded work/chapter bypass and skipPageFetch gating', () {
    test('skips search and chapter fetches when preloaded data is valid and fails safely on out-of-bounds selection', () async {
      final compiled = _compileRule(_k1XPathRule());
      final transport = _FakeTransport(
        _xpathResponder(playBody: '<video src="/media/preloaded.m3u8"></video>'),
      );
      final resolver = StreamRuleResolver(
        transport: transport,
        approvedHosts: _approvedHosts,
      );
      final preloadedWork = StreamRuleSearchItem(
        name: 'Alpha Work',
        url: Uri.parse('$_baseUrl/work/1'),
        source: '/work/1',
      );
      final preloadedRoads = <StreamRuleChapterRoad>[
        StreamRuleChapterRoad(
          index: 0,
          number: 1,
          name: '线路1',
          episodes: <StreamRuleChapter>[
            StreamRuleChapter(
              name: '第1集',
              url: Uri.parse('$_baseUrl/play/1'),
            ),
          ],
        ),
      ];

      final okResult = await resolver.resolve(
        rule: compiled,
        keyword: 'alpha',
        workMatchIndex: _FixedMatchIndex(0),
        chapterSelection: const StreamRuleChapterSelection(
          roadIndex: 0,
          episodeIndex: 0,
        ),
        preloadedWorkItem: preloadedWork,
        preloadedChapterRoads: preloadedRoads,
      );
      expect(okResult.ok, isTrue);
      expect(transport.requests, hasLength(1));
      expect(transport.requests.single.stage, StreamRuleStageKind.play);
      expect(
        okResult.lease!.consume().grant!.mediaUri.toString(),
        '$_baseUrl/media/preloaded.m3u8',
      );

      final outOfBounds = await resolver.resolve(
        rule: compiled,
        keyword: 'alpha',
        workMatchIndex: _FixedMatchIndex(0),
        chapterSelection: const StreamRuleChapterSelection(
          roadIndex: 3,
          episodeIndex: 0,
        ),
        preloadedWorkItem: preloadedWork,
        preloadedChapterRoads: preloadedRoads,
      );
      expect(outOfBounds.ok, isFalse);
      expect(outOfBounds.status, StreamRuleResolutionStatus.invalidSelection);
      expect(transport.requests, hasLength(1));
    });

    test('requiresWebview without injected sniffer does not skip static play-page fetch', () async {
      final compiled = _compileRule(_k1XPathRule()..['useWebview'] = true);
      final transport = _FakeTransport(
        _xpathResponder(playBody: '<video src="/media/fallback.mp4"></video>'),
      );
      final resolver = StreamRuleResolver(
        transport: transport,
        approvedHosts: _approvedHosts,
        webViewSniffer: null,
      );
      final result = await resolver.resolve(
        rule: compiled,
        keyword: 'alpha',
        workMatchIndex: _FixedMatchIndex(0),
        chapterSelection: const StreamRuleChapterSelection(
          roadIndex: 0,
          episodeIndex: 0,
        ),
      );
      expect(result.ok, isTrue);
      expect(
        transport.requests.where((r) => r.stage == StreamRuleStageKind.play),
        hasLength(1),
      );
      expect(
        result.lease!.consume().grant!.mediaUri.toString(),
        '$_baseUrl/media/fallback.mp4',
      );
    });

    test('extracts MacCMS player_aaaa inline media URLs for encrypt 0/1/2 and rejects unsafe or malformed payloads', () async {
      final compiled = _compileRule(_k1XPathRule());

      Future<StreamRuleResolutionResult> resolveWithPlayBody(String body) {
        final transport = _FakeTransport(_xpathResponder(playBody: body));
        final resolver = StreamRuleResolver(
          transport: transport,
          approvedHosts: _approvedHosts,
        );
        return resolver.resolve(
          rule: compiled,
          keyword: 'alpha',
          workMatchIndex: _FixedMatchIndex(0),
          chapterSelection: const StreamRuleChapterSelection(
            roadIndex: 0,
            episodeIndex: 0,
          ),
        );
      }

      final enc0 = await resolveWithPlayBody(
        '<script>var player_aaaa={"flag":"play","encrypt":0,'
        '"url":"https://cdn.example.test/v/enc0.mknvideo"};</script>',
      );
      expect(enc0.ok, isTrue);
      final grant0 = enc0.lease!.consume().grant!;
      expect(grant0.mediaUri.toString(), 'https://cdn.example.test/v/enc0.mknvideo');
      expect(grant0.kind, StreamMediaKind.mp4);

      const url1 = 'https://cdn.example.test/v/enc1.m3u8?tok=a&b=2';
      final enc1 = await resolveWithPlayBody(
        '<script>var player_aaaa={"encrypt":1,'
        '"url":"${Uri.encodeComponent(url1)}"};</script>',
      );
      expect(enc1.ok, isTrue);
      expect(enc1.lease!.consume().grant!.mediaUri.toString(), url1);

      const url2 = 'https://cdn.example.test/v/enc2.mp4?k=9';
      final b64Url2 = base64.encode(utf8.encode(Uri.encodeComponent(url2)));
      final enc2 = await resolveWithPlayBody(
        '<script>var player_aaaa={"encrypt":2,"url":"$b64Url2"};</script>',
      );
      expect(enc2.ok, isTrue);
      expect(enc2.lease!.consume().grant!.mediaUri.toString(), url2);

      final malformed = await resolveWithPlayBody(
        '<script>var player_aaaa={not valid json};</script>',
      );
      expect(malformed.ok, isFalse);
      expect(malformed.status, StreamRuleResolutionStatus.noMedia);

      final unknownEncrypt = await resolveWithPlayBody(
        '<script>var player_aaaa={"encrypt":9,'
        '"url":"https://cdn.example.test/v/skip.m3u8"};</script>',
      );
      expect(unknownEncrypt.ok, isFalse);
      expect(unknownEncrypt.status, StreamRuleResolutionStatus.noMedia);

      final unsafeLocal = await resolveWithPlayBody(
        '<script>var player_aaaa={"encrypt":0,'
        '"url":"https://localhost/v/private.m3u8"};</script>',
      );
      expect(unsafeLocal.ok, isFalse);
      expect(unsafeLocal.status, StreamRuleResolutionStatus.unsafeMedia);
    });
  });
}
