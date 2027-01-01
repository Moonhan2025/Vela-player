import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/app/stream_directory_discovery.dart';

import 'stream_play_request_test.dart' show fixtureWork, fixtureEpisode;

import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_repository_index.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_import.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/webview_media_sniffer.dart';

const origin = 'https://example.invalid';
const importer = StreamRuleImporter();
const parser = StreamRepositoryIndexParser();

Map<String, Object?> rule([Object? config]) => {
  'name': 'fixture',
  'version': '1',
  'api': 9,
  'baseURL': origin,
  'tags': ['test'],
  'icon': '/logo',
  'description': 'fixture',
  'weight': 2,
  'author': 'QA',
  'useWebview': true,
  'searchURL': '/find?q={keyword}',
  'searchList': '//article',
  'searchName': './a/text()',
  'searchResult': './a/@href',
  'chapterRoads': '//section',
  'chapterResult': './a',
  if (config != null) ...{'playMode': 'api', 'playApiConfig': config},
};

StreamRuleImportEntry imported(Object value) =>
    importer.importPayload(value).entries.single;

final class Repo implements StreamRepositoryFetcher {
  Repo(this.payload);
  final Object payload;
  final calls = <Uri>[];
  @override
  Future<StreamRepositoryFetchResponse> fetch(
    Uri uri, {
    required int maxBytes,
    StreamRequestCancellation? cancellation,
  }) async {
    calls.add(uri);
    return StreamRepositoryFetchResponse.success(
      statusCode: 200,
      headers: const {},
      uri: uri,
      bodyBytes: Uint8List.fromList(
        utf8.encode(jsonEncode(calls.length == 1 ? payload : rule())),
      ),
    );
  }
}

final class Http implements StreamRuleHttpClient {
  Http(this.answers, {this.redirect});
  final List<Object> answers;
  final String? redirect;
  final calls = <StreamRuleTransportRequest>[];
  @override
  Future<StreamRuleHttpResult> send(
    StreamRuleTransportRequest request, {
    required StreamRequestCancellation cancellation,
  }) async {
    calls.add(request);
    final body = answers[calls.length - 1];
    return StreamRuleHttpResult.success(
      StreamRuleTransportResponse(
        statusCode: 200,
        bodyText: body is String ? body : jsonEncode(body),
        finalUri: redirect == null ? request.uri : Uri.parse(redirect!),
      ),
    );
  }
}

final class Sniffer extends StreamWebViewSniffer {
  final calls = <WebViewSniffRequest>[];
  int captures = 0;
  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest request) async {
    calls.add(request);
    return const WebViewSniffResult.error(errorCode: 'no_media');
  }

  @override
  Future<WebViewPageResult> capturePage(WebViewPageRequest request) async {
    captures++;
    return const WebViewPageResult.error(errorCode: 'no_media');
  }

  @override
  Future<void> cancelSession(String sessionId) async {}
  @override
  Future<bool> showChallengeWindow(String sessionId) async => false;
  @override
  Future<void> hideChallengeWindow(String sessionId) async {}
}

Future<StreamRuleResolutionResult> run(
  Map<String, Object?> payload,
  Http http,
  Sniffer sniffer, {
  String episode = '/play?id=7&vid=v%2B2&nid=3',
  bool preload = true,
  StreamRequestCancellation? cancellation,
}) {
  final entry = imported(payload);
  expect(
    entry.compiled,
    isNotNull,
    reason: entry.diagnostics.map((e) => e.code).join(','),
  );
  return StreamRuleResolver(
    transport: http,
    approvedHosts: const ['example.invalid'],
    webViewSniffer: sniffer,
  ).resolve(
    rule: entry.compiled!,
    keyword: 'show',
    cancellation: cancellation,
    workMatchIndex: StreamRuleCallbackWorkMatchIndex((items) => 0),
    chapterSelection: const StreamRuleChapterSelection(
      roadIndex: 0,
      episodeIndex: 0,
    ),
    preloadedWorkItem: preload
        ? const StreamRuleSearchItem(name: 'show', source: 'work')
        : null,
    preloadedChapterRoads: preload
        ? [
            StreamRuleChapterRoad(
              index: 0,
              number: 1,
              name: 'A',
              episodes: [
                StreamRuleChapter(
                  name: 'ep',
                  url: Uri.parse('$origin$episode'),
                  rawUrl: episode,
                ),
              ],
            ),
          ]
        : null,
  );
}

void main() {
  const entry = {
    'name': 'fixture',
    'version': 1,
    'apiLevel': '9',
    'weight': 1,
    'tags': ['ok'],
  };
  for (final wrapper in [null, 'rules', 'sources', 'items', 'data']) {
    test(
      'index $wrapper resolves each relative alias from index URL',
      () async {
        for (final field in ['url', 'file', 'path']) {
          final entries = [
            {...entry, field: './folder/rule.json'},
          ];
          final repo = Repo(wrapper == null ? entries : {wrapper: entries});
          final client = StreamRepositoryClient(fetcher: repo);
          final snapshot = await client.loadIndex('$origin/repo/custom.json');
          final batch = await client.downloadRules(snapshot);
          expect(repo.calls.last.toString(), '$origin/repo/folder/rule.json');
          expect(
            batch.results.single.status,
            StreamRepositoryRuleStatus.pendingConfirmation,
          );
          final pending = batch.results.single.pending!;
          final confirmed = client.confirmRule(
            snapshot,
            pending,
            expectedDigest: pending.digest,
          );
          expect(confirmed.status, StreamRepositoryRuleStatus.confirmed);
          expect(confirmed.ruleUri, repo.calls.last);
        }
      },
    );
  }
  test('single-rule preview preserves the script refusal reason', () async {
    final repo = Repo({
      ...rule(),
      'extra': [
        {'jS': ''},
      ],
    });
    final client = StreamRepositoryClient(fetcher: repo);
    await expectLater(
      client.loadPreview(StreamRepositoryLocation.parse('$origin/rule.json')),
      throwsA(
        isA<StreamRepositoryException>()
            .having((e) => e.code, 'code', 'dangerous_field')
            .having((e) => e.message, 'message', contains('脚本')),
      ),
    );
  });
  test(
    'identical indexes at different roots cannot swap confirmations',
    () async {
      final index = [
        {...entry, 'path': 'folder/rule.json'},
      ];
      final client = StreamRepositoryClient(fetcher: Repo(index));
      final first = await client.loadIndex('$origin/a/index.json');
      final second = await StreamRepositoryClient(fetcher: Repo(index))
          .loadIndex('$origin/b/index.json');
      final pending = (await client.downloadRules(first))
          .results
          .single
          .pending!;
      expect(
        client
            .confirmRule(second, pending, expectedDigest: pending.digest)
            .status,
        StreamRepositoryRuleStatus.rejected,
      );
    },
  );
  test('script aliases rejected at arbitrary depth even with empty values', () {
    for (final key in ['ScRiPt', 'CUSTOMscript', 'jAvAsCrIpT', 'Js']) {
      final meta = {
        'info': [
          {key: null},
        ],
      };
      expect(
        imported({...rule(), 'metadata': meta}).diagnostics.first.code,
        'dangerous_field',
      );
      expect(
        parser
            .parseJson(
              jsonEncode([
                {...entry, 'metadata': meta},
              ]),
            )
            .rejectedEntries
            .single
            .code,
        'dangerousMetadata',
      );
      expect(
        () => parser.parseJson(
          jsonEncode({
            'rules': [entry],
            'meta': meta,
          }),
        ),
        throwsA(isA<StreamRepositoryException>()),
      );
    }
  });
  test('API levels are bounded positive integers', () {
    for (final name in ['api', 'apiLevel']) {
      for (final v in [1, '9', 10, 99]) {
        expect(imported({...rule(), name: v}).compiled, isNotNull);
      }
      for (final v in [-1, 0, 100, 'x', 1.5, null, true]) {
        expect(imported({...rule(), name: v}).compiled, isNull);
        expect(
          parser
              .parseJson(
                jsonEncode([
                  {...entry, name: v},
                ]),
              )
              .entries,
          isEmpty,
        );
      }
    }
  });
  test(
    'GET path controls selection even with decoy media and WebView flag',
    () async {
      final http = Http([
        '<root><article><a href="/work">show</a></article></root>',
        '<root><section><a href="/play?id=7&amp;vid=v%2B2&amp;nid=3">ep</a></section></root>',
        {
          'url': '$origin/decoy.mp4',
          'data': {
            'urls': [
              {'src': '/chosen.m3u8'},
            ],
          },
        },
      ]);
      final sniff = Sniffer();
      final result = await run(
        rule({
          'request': {
            'url': '/api/{id}',
            'query': {'v': '{vid}', 'n': '{nid}'},
            'headers': {'X-Video': '{vid}'},
          },
          'urlPath': r'$.data.urls[0].src',
        }),
        http,
        sniff,
        preload: false,
      );
      expect(result.status, StreamRuleResolutionStatus.ok);
      expect(
        result.lease!.consume().grant!.mediaUri.toString(),
        '$origin/chosen.m3u8',
      );
      expect(http.calls.last.uri.path, '/api/7');
      expect(http.calls.last.uri.queryParameters, {'v': 'v+2', 'n': '3'});
      expect(http.calls.last.headers['X-Video'], 'v+2');
      expect(sniff.calls, isEmpty);
      expect(sniff.captures, 0);
    },
  );
  const api = {'url': '/api', 'urlPath': r'$.data.url'};
  const answer = {
    'data': {'url': '/media/movie.mp4'},
  };
  test('HTTP preference requires an explicit mode and a validated stage', () {
    expect(imported(rule()).compiled!.preferHttpApi, isFalse);
    expect(
      imported({...rule(), 'playApiConfig': api}).compiled!.preferHttpApi,
      isFalse,
    );
    final compiled = imported(rule(api)).compiled!;
    expect(compiled.preferHttpApi, isTrue);
    expect(compiled.requiresWebview, isFalse);
    expect(compiled.playReady, isTrue);
    for (final invalid in [
      <String, Object?>{},
      {'url': '/api'},
      {'urlPath': 'data.url'},
      {...api, 'method': 'PUT'},
      {...api, 'method': true},
      {...api, 'urlPath': r'$.data[0'},
      {
        ...api,
        'body': {'q': '1'},
      },
      {...api, 'url': 'http://127.0.0.1/{vid}'},
      {...api, 'url': '/api/{undeclared}'},
      {'steps': <Object>[]},
      {'steps': List.filled(7, api)},
    ]) {
      expect(imported(rule(invalid)).compiled, isNull, reason: '$invalid');
    }
  });
  test(
    'POST JSON object and text templates safely encode substituted fields',
    () async {
      const fields = {
        'nested': {'id': '{id}', 'vid': '{vid}', 'nid': '{nid}'},
        'episode': '{episodeUrl}',
      };
      for (final body in [fields, jsonEncode(fields)]) {
        final http = Http([answer]);
        final sniff = Sniffer();
        final result = await run(
          rule({
            'request': {
              'url': '/post',
              'method': 'post',
              'bodyType': 'application/json',
              'body': body,
            },
            'response': {'jsonPath': 'data.url'},
          }),
          http,
          sniff,
          episode: '/watch?id=7&vid=a%22b&nid=8',
        );
        expect(result.ok, isTrue);
        final request = http.calls.single;
        expect(request.method, 'POST');
        expect(request.headers['Content-Type'], startsWith('application/json'));
        expect(jsonDecode(request.bodyText!), {
          'nested': {'id': '7', 'vid': 'a"b', 'nid': '8'},
          'episode': '/watch?id=7&vid=a%22b&nid=8',
        });
        expect(sniff.calls, isEmpty);
      }
    },
  );
  test('GET to POST chain extracts scalars and relative URL, encodes both form shapes', () async {
    for (final body in [
      {'vid': '{vid}', 'n': '{nid}'},
      'vid={vid}&n={nid}',
    ]) {
      final http = Http([
        {
          'data': {'video': 'a+b &c', 'next': 'form'},
        },
        {
          'data': {'playUrl': 'movie.mp4'},
        },
      ]);
      final sniff = Sniffer();
      final result = await run(
        rule({
          'steps': [
            {
              'url': '/v1/start',
              'urlPath': 'data.next',
              'extract': {'vid': 'data.video'},
            },
            {
              'request': {
                'url': '{nextUrl}',
                'method': 'POST',
                'bodyType': 'application/x-www-form-urlencoded',
                'headers': {'X-Number': '{nid}'},
                'body': body,
              },
              'playUrlPath': 'data.playUrl',
            },
          ],
        }),
        http,
        sniff,
      );
      expect(result.status, StreamRuleResolutionStatus.ok);
      expect(result.lease!.consume().grant!.mediaUri.path, '/v1/movie.mp4');
      expect(http.calls.map((r) => r.uri.path), ['/v1/start', '/v1/form']);
      final request = http.calls.last;
      expect(request.headers['X-Number'], '3');
      expect(
        request.headers['Content-Type'],
        startsWith('application/x-www-form-urlencoded'),
      );
      expect(Uri.splitQueryString(request.bodyText!), {
        'vid': 'a+b &c',
        'n': '3',
      });
      expect(sniff.calls, isEmpty);
      expect(sniff.captures, 0);
    }
  });
  test('rejects unsafe path aliases before downloading a rule', () async {
    for (final value in [
      '../escape.json',
      '/elsewhere/rule.json',
      '//127.0.0.1/a.json',
      'https://user@example.invalid/r.json',
      'http://10.0.0.1/r.json',
      'a%2fb.json',
      'a%5cb.json',
      'a%00b.json',
      'x.json?q=y',
      'x.json#z',
    ]) {
      final repo = Repo([
        entry,
        {...entry, 'name': 'bad', 'path': value},
      ]);
      final client = StreamRepositoryClient(fetcher: repo);
      final snapshot = await client.loadIndex('$origin/repo/index.json');
      final results = await client.downloadRules(snapshot);
      expect(repo.calls.map((r) => r.path), [
        '/repo/index.json',
        '/repo/fixture.json',
      ], reason: value);
      expect(results.results.where((r) => r.pending != null), hasLength(1));
    }
  });
  test('rejects script fields in nested requests, credential and forwarding headers', () {
    for (final name in [
      'Cookie',
      'Authorization',
      'Proxy-Authorization',
      'Host',
      'X-Forwarded-For',
      'X-Real-IP',
      'Forwarded',
      'Proxy-Connection',
      'X-API-Key',
      'Sec-Fetch-Site',
      'Content-Length',
    ]) {
      expect(
        imported(
          rule({
            ...api,
            'headers': {name: 'fixture'},
          }),
        ).compiled,
        isNull,
        reason: name,
      );
    }
    for (final body in [
      '{"JS":null}',
      '{"password":"fixture"}',
      {
        'items': [
          {'jAvASCript': ''},
        ],
      },
    ]) {
      expect(
        imported(rule({...api, 'method': 'POST', 'body': body})).compiled,
        isNull,
      );
    }
    expect(
      imported(
        rule({
          ...api,
          'method': 'POST',
          'bodyType': 'form',
          'body': 'cookie=fixture',
        }),
      ).compiled,
      isNull,
    );
  });
  test('expanded header injection fails before the HTTP call', () async {
    final http = Http([]);
    final sniff = Sniffer();
    final result = await run(
      rule({
        ...api,
        'headers': {'X-Video': '{vid}'},
      }),
      http,
      sniff,
      episode: '/watch?vid=x%0d%0aBad',
    );
    expect(result.ok, isFalse);
    expect(http.calls, isEmpty);
    expect(sniff.calls, isEmpty);
  });
  const unsafe = [
    'http://127.0.0.1/v.mp4',
    'http://10.0.0.1/v.mp4',
    'http://[::1]/v.mp4',
    'http://[::ffff:7f00:1]/v.mp4',
    'http://2130706433/v.mp4',
    'http://169.254.169.254/v.mp4',
    'https://user@example.invalid/v.mp4',
    '$origin/v.mp4?token=secret',
    '$origin/v.mp4?%61uth=x',
    'file:///blocked.mp4',
  ];
  test(
    'unsafe media and final redirects cannot fall back to browser',
    () async {
      for (final url in unsafe) {
        for (final http in [
          Http([
            {
              'data': {'url': url},
            },
          ]),
          Http([answer], redirect: url),
        ]) {
          final sniff = Sniffer();
          final result = await run(rule(api), http, sniff);
          expect(result.lease, isNull, reason: url);
          expect(sniff.calls, isEmpty);
          expect(sniff.captures, 0);
        }
      }
    },
  );
  test(
    'intermediate response cannot expand host allowlist or credentials',
    () async {
      for (final url in [...unsafe, 'https://other.example.invalid/next']) {
        final http = Http([
          {'next': url},
          answer,
        ]);
        final sniff = Sniffer();
        final result = await run(
          rule({
            'steps': [
              {'url': '/start', 'urlPath': 'next'},
              {...api, 'url': '{nextUrl}'},
            ],
          }),
          http,
          sniff,
        );
        expect(result.ok, isFalse);
        expect(http.calls, hasLength(1), reason: url);
        expect(sniff.calls, isEmpty);
      }
    },
  );
  test('cancellation and missing or nonmedia values never sniff', () async {
    for (final body in [
      '{',
      {
        'data': {'url': '/index.html'},
      },
      {'other': '/decoy.mp4'},
      answer,
    ]) {
      final sniff = Sniffer();
      final http = Http([body]);
      final result = await run(
        rule(api),
        http,
        sniff,
        cancellation: body == answer
            ? (StreamRequestCancellation()..cancel())
            : null,
      );
      expect(result.ok, isFalse);
      if (body == answer) expect(http.calls, isEmpty);
      expect(sniff.calls, isEmpty);
    }
  });
  test(
    'three exact boolean channel keys and legacy WebView bridge hints',
    () async {
      final url = Uri.parse(origin);
      final defaults = WebViewSniffRequest(
        sessionId: 'test',
        url: url,
      ).toChannelArguments();
      expect(defaults['fastStart'], isFalse);
      expect(defaults['useLegacyParser'], isFalse);
      expect(defaults['adBlocker'], isTrue);
      final explicit = WebViewSniffRequest(
        sessionId: 'test',
        url: url,
        fastStart: true,
      ).toChannelArguments();
      expect(explicit['fastStart'], isTrue);
      final sniff = Sniffer();
      await run(
        {...rule(), 'useLegacyParser': true, 'adBlocker': false},
        Http(['<html></html>']),
        sniff,
      );
      final args = sniff.calls.single.toChannelArguments();
      expect(args['useLegacyParser'], isTrue);
      expect(args['adBlocker'], isFalse);
      expect(args['fastStart'], isFalse);
      expect(
        imported({...rule(), 'adBlocker': 'false'}).compiled?.adBlocker,
        isFalse,
      );
      expect(
        imported({...rule(), 'useLegacyParser': 1}).compiled?.useLegacyParser,
        isTrue,
      );
    },
  );
  test('Fix3 production session allows only fixed public stage hosts', () {
    final compiled = imported(
      rule({
        'steps': [
          {
            'url': '/lookup',
            'extract': {'vid': 'id'},
          },
          {'url': '//next.example.invalid/movie/{vid}', 'urlPath': 'media'},
        ],
      }),
    ).compiled!;
    final binding = StreamProbeSource(
      StreamEpisodeProbeInput(
        rules: [compiled],
        work: fixtureWork(),
        episode: fixtureEpisode,
      ),
      compiled,
    );
    addTearDown(binding.session.closeOwnedOnce);
    expect(
      binding.session.transport.allowedHosts,
      unorderedEquals(['example.invalid', 'next.example.invalid']),
    );
  });
  const adapter = StreamRuleAdapter();
  Map<String, Object?> apiSearch(Map<String, Object?> request) => {
    ...rule(),
    'searchMode': 'api',
    'searchApiConfig': {
      'request': request,
      'listPath': r'$.list',
      'namePath': r'$.name',
      'sourcePath': 'id',
    },
  };
  test('Fix3 production directory capture keeps POST out of WebView', () async {
    for (final method in ['GET', 'POST']) {
      final compiled = imported(apiSearch({'url': '/search', 'method': method}))
          .compiled!;
      final http = Http([
        {'list': <Object>[]},
      ]);
      final input = StreamEpisodeProbeInput(
        rules: [compiled],
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: http,
      );
      final source = StreamProbeSource(input, compiled);
      addTearDown(source.session.closeOwnedOnce);
      final sniffer = Sniffer();
      await StreamEpisodeProbe(
        input,
        sniffer,
      ).runProbe(source, StreamRequestCancellation());
      expect(http.calls.single.method, method);
      expect(sniffer.captures, method == 'GET' ? 1 : 0);
    }
  });

  test('Fix3 negative and malformed array indexes cannot be keys', () {
    for (final path in [r'$.rows[-]', r'$bad', r'$.rows[0x1]', r'$..id..a..b', r'$.rows[::0]']) {
      expect(
        imported(rule({'url': '/p', 'urlPath': path})).compiled,
        isNull,
        reason: path,
      );
    }
  });
  test('Fix3 rejects unsupported explicit charset before sending', () {
    expect(
      imported(
        apiSearch({
          'url': '/p',
          'method': 'POST',
          'bodyType': 'form',
          'charset': 'gbk',
        }),
      ).compiled,
      isNull,
    );
  });
  test('Fix3 API outage has a response diagnostic', () async {
    final result = await run(
      apiSearch({'url': '/find', 'method': 'POST'}),
      Http(['maintenance']),
      Sniffer(),
      preload: false,
    );
    expect(result.status, StreamRuleResolutionStatus.parseFailed);
    expect(result.diagnosticCode, 'unexpected_api_response');
  });

  test('Fix3 missing chapter cannot be activated', () {
    final item = imported({
      'name': 'partial',
      'baseUrl': origin,
      'useWebview': true,
      'search': {
        'url': '/a',
        'list': '//a',
        'name': './text()',
        'result': './@href',
      },
      'play': {
        'url': '/play',
        'list': '//a',
        'name': './text()',
        'result': './@href',
      },
    });
    expect(item.persisted, isFalse);
  });
  test('Fix3 empty chapter containers trigger empty directory', () {
    expect(
      adapter.parseChapterRoadsResponse(
        imported(rule()).compiled!,
        const StreamRuleTransportResponse(
          statusCode: 200,
          bodyText: '<section></section>',
        ),
      ),
      isEmpty,
    );
  });
  test('Fix3 HTML API fallback GET once and POST never', () async {
    for (final method in ['GET', 'POST']) {
      final sniff = Sniffer();
      final result = await run(
        apiSearch({'url': '/api', 'method': method}),
        Http(['<html>maintenance</html>']),
        sniff,
        preload: false,
      );
      expect(sniff.captures, method == 'GET' ? 1 : 0);
      expect(result.status, isNot(StreamRuleResolutionStatus.invalidRule));
    }
  });
  test('Fix3 undeclared templates and modes rejected', () {
    for (final field in [
      {'searchURL': '/find?q={nope}'},
      {'referer': '{nid}'},
      {'searchURL': '/q=%s'},
      {'playMode': 'unknown'},
    ]) {
      expect(
        imported({...rule(), ...field}).compiled,
        isNull,
        reason: '$field',
      );
    }
  });
  test('Fix3 expands base and whitespace placeholders in URL and headers', () {
    final entry = imported({
      ...rule(),
      'searchURL': '{baseURL}/find?q={{ keyword }}',
      'referer': '{baseUrl}/',
    });
    final req = adapter.buildSearchRequest(entry.compiled!, keyword: 'a+b');
    expect(req.uri.queryParameters['q'], 'a+b');
    expect(req.uri.path, '/find');
    expect(req.headers['Referer'], '$origin/');
  });
  test('Fix3 form charset and repeated parameters', () {
    final request = {
      'method': 'POST',
      'url': '/find?t=a&t=b',
      'query': {'p': '{page}'},
      'bodyType': 'application/x-www-form-urlencoded; charset=UTF-8',
      'body': {
        'a': ['{keyword}', 'b'],
      },
    };
    final req = adapter.buildSearchRequest(
      imported(apiSearch(request)).compiled!,
      keyword: 'x +',
    );
    expect(req.uri.queryParametersAll['t'], ['a', 'b']);
    expect(req.bodyText, 'a=x+%2B&a=b');
    expect(
      imported(apiSearch({...request, 'bodyType': 'form;charset=gbk'}))
          .compiled,
      isNull,
    );
  });
  test('Fix3 XPath declared road label and display-only episode text', () {
    final entry = imported({
      ...rule(),
      'chapterRoadName': './b/text()',
      'chapterResult': './a/text()',
    });
    final road = adapter
        .parseChapterRoadsResponse(
          entry.compiled!,
          const StreamRuleTransportResponse(
            statusCode: 200,
            bodyText: '<section title="fallback"><b>line</b><a href="/real">one</a><a>two</a></section>',
          ),
        )
        .single;
    expect(road.episodes.single.url!.path, '/real');
    expect(road.name, 'line');
  });
  test('Fix3 fixed next API host and expanded grant', () async {
    final http = Http([
      {'id': '5'},
      {'media': '$origin/m.mp4'},
    ]);
    final result = await run(
      rule({
        'steps': [
          {
            'url': '/lookup',
            'extract': {'vid': 'id'},
          },
          {
            'url': '//next.example.invalid/movie/{vid}',
            'headers': {'Referer': '$origin/{vid}'},
            'urlPath': 'media',
          },
        ],
      }),
      http,
      Sniffer(),
    );
    expect(result.status, StreamRuleResolutionStatus.ok);
    expect(http.calls.last.uri.host, 'next.example.invalid');
    expect(result.lease!.consume().grant!.headers['Referer'], '$origin/5');
  });
  test('Fix3 JSONPath root wins over context and recursive descent fails', () {
    final entry = imported(apiSearch({'url': '/q'}));
    final item = adapter
        .parseSearchResponse(
          entry.compiled!,
          const StreamRuleTransportResponse(
            statusCode: 200,
            bodyText: '{"name":"root","list":[{"id":"7","name":"row"}]}',
          ),
        )
        .single;
    expect(item.name, 'root');
    expect(
      imported(rule({'url': '/p', 'urlPath': r'$.a..b..c..d'})).compiled,
      isNull,
    );
  });
  test('Fix3 bare index isolates broken rows', () async {
    final snapshot = await StreamRepositoryClient(
      fetcher: Repo([
        entry,
        null,
        <String, Object?>{},
        {'name': 'bad', 'version': 1, 'js': null},
      ]),
    ).loadIndex('$origin/index.json');
    expect(snapshot.index.entries, hasLength(1));
    expect(snapshot.index.rejectedEntries, hasLength(3));
  });
  test('Fix3 version, capability aliases and switches', () async {
    final client = StreamRepositoryClient(
      fetcher: Repo([
        {
          ...entry,
          'version': '1.0',
          'useNativePlayer': '1',
          'requires': {'multiSources': 1},
        },
      ]),
    );
    final snapshot = await client.loadIndex('$origin/index.json');
    final result = (await client.downloadRules(snapshot)).results.single;
    expect(result.status, StreamRepositoryRuleStatus.pendingConfirmation);
    expect(
      client
          .confirmRule(
            snapshot,
            result.pending!,
            expectedDigest: result.pending!.digest,
          )
          .rule!
          .declaredVersion,
      snapshot.index.entries.single.version,
    );
    expect(
      imported({...rule(), 'useWebview': 'true', 'enabled': 1}).requiresWebview,
      isTrue,
    );
  });
}
