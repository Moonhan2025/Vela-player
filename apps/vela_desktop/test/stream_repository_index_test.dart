import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_repository_index.dart';

const _repoDirectory = 'https://repo.example.test/rules/';
const _repoIndex = '${_repoDirectory}index.json';
const _siteBase = 'https://site.example.test/';

Map<String, Object?> _k1Rule({
  required String name,
  String version = '1',
  bool useWebview = false,
  bool antiCrawlerEnabled = false,
  bool useNativePlayer = true,
  List<String> requiredCapabilities = const <String>[],
}) =>
    <String, Object?>{
      'name': name,
      'version': version,
      'api': '10',
      'type': 'anime',
      'baseURL': _siteBase,
      'muliSources': true,
      'useWebview': useWebview,
      'useNativePlayer': useNativePlayer,
      'antiCrawlerEnabled': antiCrawlerEnabled,
      'searchURL': '${_siteBase}find?q=@keyword',
      'searchList': '//article',
      'searchName': '//a',
      'searchResult': '//a',
      'chapterRoads': '//section',
      'chapterResult': '//a',
      'userAgent': '',
      if (requiredCapabilities.isNotEmpty)
        'requiredCapabilities': requiredCapabilities,
    };

Map<String, Object?> _indexEntry(
  String name, {
  String version = '1',
  bool useNativePlayer = true,
  bool antiCrawlerEnabled = false,
  String author = 'fixture-author',
  String lastUpdate = '2026-01-01',
  List<String>? requiredCapabilities,
}) =>
    <String, Object?>{
      'name': name,
      'version': version,
      'useNativePlayer': useNativePlayer,
      'antiCrawlerEnabled': antiCrawlerEnabled,
      'author': author,
      'lastUpdate': lastUpdate,
      'requiredCapabilities': ?requiredCapabilities,
    };

Map<String, String> _jsonHeaders() => <String, String>{
      'content-type': 'application/json; charset=utf-8',
    };

StreamRepositoryFetchResponse _ok(
  Uri uri,
  String body, {
  Map<String, String> headers = const <String, String>{},
  Uri? finalUri,
}) =>
    StreamRepositoryFetchResponse.success(
      statusCode: 200,
      headers: headers,
      bodyBytes: Uint8List.fromList(utf8.encode(body)),
      uri: finalUri ?? uri,
    );

StreamRepositoryFetchResponse _okBytes(
  Uri uri,
  List<int> bytes, {
  Map<String, String> headers = const <String, String>{},
  Uri? finalUri,
}) =>
    StreamRepositoryFetchResponse.success(
      statusCode: 200,
      headers: headers,
      bodyBytes: Uint8List.fromList(bytes),
      uri: finalUri ?? uri,
    );

StreamRepositoryFetchResponse _html(Uri uri, String body) => _ok(
      uri,
      body,
      headers: <String, String>{'content-type': 'text/html; charset=utf-8'},
    );

typedef _Route = Future<StreamRepositoryFetchResponse> Function(
  Uri uri,
  int maxBytes,
);

final class _FakeFetcher implements StreamRepositoryFetcher {
  _FakeFetcher(this._routes);

  final Map<String, _Route> _routes;
  final List<Uri> requests = <Uri>[];
  int active = 0;
  int maxActive = 0;
  Duration delay = Duration.zero;

  @override
  Future<StreamRepositoryFetchResponse> fetch(
    Uri uri, {
    required int maxBytes,
    StreamRequestCancellation? cancellation,
  }) async {
    requests.add(uri);
    active += 1;
    if (active > maxActive) maxActive = active;
    try {
      if (delay > Duration.zero) {
        await Future<void>.delayed(delay);
      }
      if (cancellation?.isCancelled ?? false) {
        return StreamRepositoryFetchResponse.failure('cancelled', '请求已取消');
      }
      final handler = _routes[uri.toString()];
      if (handler == null) {
        return StreamRepositoryFetchResponse.failure(
          'httpError',
          '服务器返回错误状态',
          statusCode: 404,
        );
      }
      final response = await handler(uri, maxBytes);
      if (response.ok && response.bodyBytes.length > maxBytes) {
        return StreamRepositoryFetchResponse.failure(
          'responseTooLarge',
          '响应内容超过大小限制',
        );
      }
      return response;
    } finally {
      active -= 1;
    }
  }
}

List<String> _requestedNames(_FakeFetcher fetcher) => fetcher.requests
    .map((uri) => uri.pathSegments.isEmpty ? '' : uri.pathSegments.last)
    .toList();

Future<HttpServer> _serveLoopback(
  FutureOr<void> Function(HttpRequest request) handler,
) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) async {
    try {
      await handler(request);
    } catch (_) {
      try {
        await request.response.close();
      } catch (_) {
        // Client closed the connection.
      }
    }
  });
  addTearDown(() => server.close(force: true));
  return server;
}

StreamTransport _loopbackRepositoryTransport() => StreamTransport(
      allowedHosts: const <String>{'127.0.0.1'},
      addressPolicy: const StreamAddressPolicy.isolatedLoopbackForTesting(
        allowInsecureHttp: true,
      ),
      timeout: const Duration(seconds: 2),
      maxResponseBytes: 1024 * 1024,
      maxConcurrentRequests: 4,
      minimumRequestInterval: Duration.zero,
    );

void main() {
  test('JSON files preserve exact requests and sibling scope', () async {
    const file = '${_repoDirectory}v1/Foo.JSON';
    final location = StreamRepositoryLocation.parse(file);
    expect(location.indexUri.toString(), file);
    expect(location.upstreamId, file);
    expect(
      location.ruleUriFor('Other').toString(),
      '${_repoDirectory}v1/Other.json',
    );
    expect(
      StreamRepositoryLocation.parse('$file/').indexUri.toString(),
      '$file/index.json',
    );
    final routes = <String, _Route>{
      file: (uri, _) async => _ok(uri, jsonEncode(_k1Rule(name: 'Single'))),
    };
    final fetcher = _FakeFetcher(routes);
    final client = StreamRepositoryClient(fetcher: fetcher);
    final preview = await client.loadPreview(location);
    expect(preview.index, isNull);
    expect(jsonDecode(preview.singleRule!)['name'], 'Single');
    routes[file] = (uri, _) async =>
        _ok(uri, jsonEncode([_indexEntry('Other')]));
    expect((await client.loadIndex(file)).entries.single.name, 'Other');
    expect(fetcher.requests.map((u) => u.toString()), [file, file]);
  });

  test('HTTP response codes survive the real loopback transport', () async {
    final paths = <String>[];
    final server = await _serveLoopback((request) async {
      paths.add(request.uri.path);
      request.response.statusCode = int.parse(request.uri.pathSegments.first);
      await request.response.close();
    });
    final transport = _loopbackRepositoryTransport();
    addTearDown(transport.close);
    final client = StreamRepositoryClient(
      fetcher: StreamTransportRepositoryFetcher(transport),
    );
    for (final status in [403, 404, 502]) {
      final location = StreamRepositoryLocation.isolatedLoopbackForTesting(
        Uri.parse('http://127.0.0.1:${server.port}/$status/foo.json'),
      );
      await expectLater(
        client.loadPreview(location),
        throwsA(
          isA<StreamRepositoryException>()
              .having((e) => e.statusCode, 'status', status)
              .having((e) => e.message, 'message', contains('HTTP $status')),
        ),
      );
      expect(paths.last, '/$status/foo.json');
    }
  });

  test(
    'remote inspection separates transport, syntax and incompatible formats',
    () async {
      final routes = <String, _Route>{};
      final client = StreamRepositoryClient(fetcher: _FakeFetcher(routes));
      for (final (body, label) in [
        ('{"schemaVersion":1,"mediaSources":[],"items":[]}', '外部订阅包'),
        ('{"api_site":{}}', 'CMS'),
        (
          '[{"name":"x","version":"1","magnet":"magnet:?xt=fixture"}]',
          'BT / 磁力',
        ),
        ('{"torrents":[]}', 'BT / 磁力'),
        ('<html>fixture</html>', 'HTML'),
        ('{"invalid":}', 'JSON 语法错误'),
        ('{"other":0}', 'Kazumi'),
      ]) {
        routes[_repoIndex] = (uri, _) async => _ok(uri, body);
        await expectLater(
          client.loadIndex(_repoIndex),
          throwsA(
            isA<StreamRepositoryException>()
                .having((e) => e.isNetworkFailure, 'network', false)
                .having((e) => e.message, 'message', contains(label)),
          ),
        );
      }
      for (final (error, label) in [
        (TimeoutException('fixture'), '超时'),
        (const TlsException(), 'TLS'),
      ]) {
        routes[_repoIndex] = (_, _) async => throw error;
        await expectLater(
          client.loadIndex(_repoIndex),
          throwsA(
            isA<StreamRepositoryException>().having(
              (e) => e.message,
              'stage',
              contains(label),
            ),
          ),
        );
      }
    },
  );

  group('repository location and payload recognition', () {
    test('normalizes HTTPS directory and index URLs strictly', () {
      final fromDirectory =
          StreamRepositoryLocation.parse('https://repo.example.test/rules');
      expect(fromDirectory.directoryUri.toString(), _repoDirectory);
      expect(fromDirectory.indexUri.toString(), _repoIndex);
      expect(fromDirectory.host, 'repo.example.test');
      expect(fromDirectory.origin, 'https://repo.example.test');
      expect(fromDirectory.ruleUriFor('k1_fixture_01').toString(),
          'https://repo.example.test/rules/k1_fixture_01.json');

      final fromIndex =
          StreamRepositoryLocation.parse(_repoIndex);
      expect(fromIndex.directoryUri.toString(), _repoDirectory);
      expect(fromIndex.indexUri.toString(), _repoIndex);

      final root = StreamRepositoryLocation.parse('https://repo.example.test');
      expect(root.directoryUri.toString(), 'https://repo.example.test/');
      expect(root.indexUri.toString(), 'https://repo.example.test/index.json');

      final rejected = <String>[
        '',
        'http://repo.example.test/rules/',
        'https://user:pass@repo.example.test/rules/',
        'https://repo.example.test/rules/?token=x',
        'https://repo.example.test/rules/#frag',
        'https://repo.example.test:8443/rules/',
        'https://repo.example.test/rules/../other/',
        'https://repo.example.test/rules/%2e%2e/other/',
        'https://repo.example.test/rules/%2fother/',
        'https://repo.example.test/rules//other/',
        'https://repo.example.test/rules\\other/',
      ];
      for (final raw in rejected) {
        expect(
          () => StreamRepositoryLocation.parse(raw),
          throwsA(isA<StreamRepositoryException>()),
          reason: raw,
        );
      }

      for (final name in <String>[
        '',
        '.',
        '..',
        '.hidden',
        '../escape',
        'a/b',
        r'a\b',
        'a%2fb',
        'a?b',
        'a#b',
        ' a',
        'a ',
        'a\nb',
        'a' * 129,
      ]) {
        expect(StreamRepositoryLocation.isSafeRuleName(name), isFalse,
            reason: name);
      }
      expect(StreamRepositoryLocation.isSafeRuleName('k1_fixture_01'), isTrue);
    });

    test('classifies index, single rule, batch, web page, and unknown', () {
      final flatIndex = jsonEncode(<Object?>[
        for (var i = 1; i <= 2; i++) _indexEntry('fixture_$i'),
      ]);
      final multiIndex = jsonEncode(<String, Object?>{
        'collections': <String, Object?>{
          'main': <Object?>[_indexEntry('fixture_1')],
          'extra': <Object?>[_indexEntry('fixture_2')],
        },
      });
      final singleRule = jsonEncode(_k1Rule(name: 'fixture_1'));
      final ruleBatch = jsonEncode(<Object?>[
        _k1Rule(name: 'fixture_1'),
        _k1Rule(name: 'fixture_2'),
      ]);
      const page = '''<!doctype html>
<html><head><title>Fixture page</title></head><body>fixture</body></html>
''';

      expect(StreamRepositoryPayloadClassifier.classifyText(flatIndex),
          StreamRepositoryPayloadKind.ruleIndex);
      expect(StreamRepositoryPayloadClassifier.classifyText(multiIndex),
          StreamRepositoryPayloadKind.ruleIndex);
      expect(StreamRepositoryPayloadClassifier.classifyText(singleRule),
          StreamRepositoryPayloadKind.singleRule);
      expect(StreamRepositoryPayloadClassifier.classifyText(ruleBatch),
          StreamRepositoryPayloadKind.ruleBatch);
      expect(StreamRepositoryPayloadClassifier.classifyText(page),
          StreamRepositoryPayloadKind.webPage);
      expect(
        StreamRepositoryPayloadClassifier.classifyText('fixture',
            contentType: 'text/html; charset=utf-8'),
        StreamRepositoryPayloadKind.webPage,
      );
      expect(StreamRepositoryPayloadClassifier.classifyText('{"unknown":1}'),
          StreamRepositoryPayloadKind.unknown);
      expect(StreamRepositoryPayloadClassifier.classifyText('{broken'),
          StreamRepositoryPayloadKind.unknown);
      expect(StreamRepositoryPayloadClassifier.classifyBytes(
          utf8.encode(ruleBatch)),
          StreamRepositoryPayloadKind.ruleBatch);

      final indexInspection = StreamRepositoryPayloadInspector.inspectText(
        flatIndex,
      );
      expect(indexInspection.kind, StreamRepositoryPayloadKind.ruleIndex);
      expect(indexInspection.index, isNotNull);
      expect(indexInspection.index!.entries, hasLength(2));

      final singleInspection = StreamRepositoryPayloadInspector.inspectText(
        singleRule,
      );
      expect(singleInspection.kind, StreamRepositoryPayloadKind.singleRule);
      expect(singleInspection.importBatch, isNotNull);
      expect(singleInspection.importBatch!.persistedRules, hasLength(1));

      final batchInspection = StreamRepositoryPayloadInspector.inspectText(
        ruleBatch,
      );
      expect(batchInspection.kind, StreamRepositoryPayloadKind.ruleBatch);
      expect(batchInspection.importBatch!.persistedRules, hasLength(2));

      final pageInspection = StreamRepositoryPayloadInspector.inspectText(
        page,
        contentType: 'text/html',
      );
      expect(pageInspection.kind, StreamRepositoryPayloadKind.webPage);
      expect(pageInspection.index, isNull);
      expect(pageInspection.importBatch, isNull);
    });

    test('normalizes flat 13-item K1 index and multi-collection index', () {
      final flat = <Object?>[
        for (var i = 1; i <= 13; i++)
          _indexEntry(
            'k1_fixture_${i.toString().padLeft(2, '0')}',
            useNativePlayer: i.isEven,
            author: 'fixture-author-$i',
            lastUpdate: '2026-01-${i.toString().padLeft(2, '0')}',
          ),
      ];
      final index = const StreamRepositoryIndexParser()
          .parseJson(jsonEncode(flat));
      expect(index.collections, hasLength(1));
      expect(index.collections.single.name, 'default');
      expect(index.entries, hasLength(13));
      expect(index.rejectedEntries, isEmpty);
      expect(index.entries.first.name, 'k1_fixture_01');
      expect(index.entries.last.name, 'k1_fixture_13');
      expect(index.entries.first.sourceOrder, 0);
      expect(index.entries.last.sourceOrder, 12);
      expect(index.entries[1].useNativePlayer, isTrue);
      expect(index.entries[0].useNativePlayer, isFalse);
      expect(index.entries.first.author, 'fixture-author-1');
      expect(index.entries.first.lastUpdate, '2026-01-01');
      expect(index.entries.first.collection, 'default');

      final multiJson = jsonEncode(<String, Object?>{
        'collections': <String, Object?>{
          'main': <Object?>[
            _indexEntry('main_1'),
            _indexEntry('main_2', version: '2'),
          ],
          'extra': <Object?>[
            _indexEntry('extra_1'),
          ],
        },
      });
      final multi =
          const StreamRepositoryIndexParser().parseJson(multiJson);
      expect(multi.collections.map((collection) => collection.name).toList(),
          <String>['main', 'extra']);
      expect(multi.entries.map((entry) => entry.name).toList(),
          <String>['main_1', 'main_2', 'extra_1']);
      expect(multi.entries.map((entry) => entry.version).toList(),
          <String>['1', '2', '1']);

      final partialJson = jsonEncode(<Object?>[
        _indexEntry('valid_1'),
        _indexEntry('../escape'),
        _indexEntry('valid_2', version: ''),
        <String, Object?>{..._indexEntry('secret_1'), 'token': 'fixture-secret'},
        _indexEntry('valid_3', requiredCapabilities: <String>['nativePlayer']),
      ]);
      final partial =
          const StreamRepositoryIndexParser().parseJson(partialJson);
      expect(partial.entries.map((entry) => entry.name).toList(),
          <String>['valid_1', 'valid_3']);
      expect(partial.rejectedEntries, hasLength(3));
      expect(partial.rejectedEntries.map((entry) => entry.code).toList(),
          containsAll(<String>['unsafeRuleName', 'invalidVersion', 'secretMetadata']));
    });

    test('rejects web page, non-index, oversized entries, and gzip bombs', () async {
      const parser = StreamRepositoryIndexParser();
      expect(
        () => parser.parseJson(
          '<!doctype html><html><body>fixture</body></html>',
        ),
        throwsA(predicate((Object? error) =>
            error is StreamRepositoryException &&
            error.code == 'webPageDetected')),
      );
      expect(
        () => parser.parseJson(jsonEncode(_k1Rule(name: 'fixture_1'))),
        throwsA(predicate((Object? error) =>
            error is StreamRepositoryException && error.code == 'notIndex')),
      );
      expect(
        () => parser.parseJson(
          jsonEncode(<Object?>[
            _indexEntry('fixture_1'),
            _indexEntry('fixture_2'),
            _indexEntry('fixture_3'),
          ]),
          maxEntries: 2,
        ),
        throwsA(predicate((Object? error) =>
            error is StreamRepositoryException &&
            error.code == 'tooManyEntries')),
      );

      final entries = <Object?>[
        for (var i = 1; i <= 13; i++)
          _indexEntry('k1_fixture_${i.toString().padLeft(2, '0')}'),
      ];
      final indexJson = jsonEncode(entries);
      final compressed =
          Uint8List.fromList(gzip.encode(utf8.encode(indexJson)));
      final fetcher = _FakeFetcher(<String, _Route>{
        _repoIndex: (uri, maxBytes) async => _okBytes(
              uri,
              compressed,
              headers: <String, String>{
                'content-type': 'application/json',
                'content-encoding': 'gzip',
              },
            ),
      });
      final client = StreamRepositoryClient(fetcher: fetcher);
      final snapshot = await client.loadIndex('https://repo.example.test/rules');
      expect(snapshot.entries, hasLength(13));
      expect(snapshot.requestHost, 'repo.example.test');
      expect(snapshot.indexDigest,
          sha256.convert(utf8.encode(indexJson)).toString());
      expect(snapshot.declaration.indexDigest, snapshot.indexDigest);
      expect(snapshot.declaration.indexByteLength,
          utf8.encode(indexJson).length);
      expect(snapshot.recomputeIndexDigest(), snapshot.indexDigest);
      final declarationJson = snapshot.declaration.toJson();
      expect(declarationJson['requestHost'], 'repo.example.test');
      expect(declarationJson['indexDigest'], snapshot.indexDigest);
      expect(declarationJson['directoryUri'], _repoDirectory);
      expect(declarationJson['indexUri'], _repoIndex);
      expect(declarationJson.toString().contains(_siteBase), isFalse);
      expect(declarationJson.toString().contains('popularity'), isFalse);
      expect(declarationJson.toString().contains('recommend'), isFalse);

      final bombJson = jsonEncode(<Object?>[
        for (var i = 0; i < 40; i++)
          _indexEntry('bomb_${i}_${'x' * 200}'),
      ]);
      final bombCompressed =
          Uint8List.fromList(gzip.encode(utf8.encode(bombJson)));
      final bombFetcher = _FakeFetcher(<String, _Route>{
        _repoIndex: (uri, maxBytes) async => _okBytes(
              uri,
              bombCompressed,
              headers: <String, String>{
                'content-type': 'application/json',
                'content-encoding': 'gzip',
              },
            ),
      });
      final bombClient = StreamRepositoryClient(
        fetcher: bombFetcher,
        limits: StreamRepositoryLimits(maxIndexBytes: 512),
      );
      await expectLater(
        bombClient.loadIndex('https://repo.example.test/rules'),
        throwsA(predicate((Object? error) =>
            error is StreamRepositoryException &&
            error.code == 'responseTooLarge')),
      );
    });
  });

  group('client fetch, capability, retry, and confirmation', () {
    test('downloads with concurrency 2, capabilities, partial failures, and retry',
        () async {
      const goodName = 'RuleGood';
      const good2Name = 'RuleGood2';
      const mismatchName = 'RuleVersionMismatch';
      const unknownName = 'RuleUnknown';
      const webviewName = 'RuleWebview';
      const antiName = 'RuleAntiCrawler';
      const preUnknownName = 'RulePreUnknown';
      const failName = 'RuleFail';
      const pageName = 'RulePage';
      const redirectName = 'RuleRedirect';
      const badName = 'RuleBad';

      final indexEntries = <Object?>[
        _indexEntry(goodName),
        _indexEntry(good2Name),
        _indexEntry(mismatchName, version: '2'),
        _indexEntry(unknownName),
        _indexEntry(webviewName),
        _indexEntry(antiName, antiCrawlerEnabled: true),
        _indexEntry(preUnknownName,
            requiredCapabilities: <String>['mysteryCapability']),
        _indexEntry(failName),
        _indexEntry(pageName),
        _indexEntry(redirectName),
        _indexEntry(badName),
      ];
      final bodies = <String, String>{
        goodName: jsonEncode(_k1Rule(name: goodName)),
        good2Name: jsonEncode(_k1Rule(name: good2Name)),
        mismatchName: jsonEncode(_k1Rule(name: mismatchName, version: '1')),
        unknownName: jsonEncode(_k1Rule(
          name: unknownName,
          requiredCapabilities: <String>['futureEngine'],
        )),
        webviewName: jsonEncode(_k1Rule(name: webviewName, useWebview: true)),
        antiName: jsonEncode(_k1Rule(
          name: antiName,
          antiCrawlerEnabled: true,
        )),
        failName: jsonEncode(_k1Rule(name: failName)),
        badName: jsonEncode(<String, Object?>{
          'name': badName,
          'version': '1',
          'eval': 'run()',
        }),
      };

      final routes = <String, _Route>{
        _repoIndex: (uri, maxBytes) async => _ok(
              uri,
              jsonEncode(indexEntries),
              headers: _jsonHeaders(),
            ),
      };
      for (final entry in bodies.entries) {
        if (entry.key == failName) continue;
        routes[Uri.parse('$_repoDirectory${entry.key}.json').toString()] =
            (uri, maxBytes) async =>
                _ok(uri, entry.value, headers: _jsonHeaders());
      }
      routes[Uri.parse('$_repoDirectory$pageName.json').toString()] =
          (uri, maxBytes) async => _html(uri, '<html><body>fixture page</body></html>');
      routes[Uri.parse('$_repoDirectory$redirectName.json').toString()] =
          (uri, maxBytes) async => _ok(
                uri,
                jsonEncode(_k1Rule(name: redirectName)),
                headers: _jsonHeaders(),
                finalUri: Uri.parse('https://other.example.test/rules/$redirectName.json'),
              );

      final fetcher = _FakeFetcher(routes)
        ..delay = const Duration(milliseconds: 15);
      final client = StreamRepositoryClient(fetcher: fetcher);
      final snapshot =
          await client.loadIndex('https://repo.example.test/rules');
      fetcher.requests.clear();
      fetcher.maxActive = 0;

      final batch = await client.downloadRules(snapshot);
      expect(batch.results, hasLength(indexEntries.length));
      expect(fetcher.maxActive, 2);
      expect(fetcher.maxActive, lessThanOrEqualTo(2));
      expect(
        fetcher.requests.every((uri) =>
            uri.host == 'repo.example.test' &&
            uri.path.startsWith('/rules/') &&
            uri.userInfo.isEmpty &&
            uri.query.isEmpty &&
            urlsafe(uri)),
        isTrue,
      );
      expect(
        _requestedNames(fetcher).contains('$preUnknownName.json'),
        isFalse,
      );
      expect(
        fetcher.requests.any((uri) => uri.host == 'site.example.test'),
        isFalse,
      );

      final good = batch.resultFor('default/$goodName')!;
      expect(good.status, StreamRepositoryRuleStatus.pendingConfirmation);
      expect(good.ruleUri!.toString(), '$_repoDirectory$goodName.json');
      expect(good.digest, sha256.convert(utf8.encode(bodies[goodName]!)).toString());
      expect(good.byteLength, utf8.encode(bodies[goodName]!).length);
      expect(good.preview, isNotNull);
      expect(good.rule, isNull);
      expect(good.compiled, isNull);
      expect(good.declarativeReady, isTrue);
      expect(good.livePlayable, isFalse);
      expect(good.pending, isNotNull);
      expect(good.toJson()['requestHost'], 'repo.example.test');
      expect(good.toJson()['digest'], good.digest);

      expect(batch.resultFor('default/$good2Name')!.status,
          StreamRepositoryRuleStatus.pendingConfirmation);
      expect(batch.resultFor('default/$mismatchName')!.status,
          StreamRepositoryRuleStatus.versionMismatch);
      final unknown = batch.resultFor('default/$unknownName')!;
      expect(unknown.status,
          StreamRepositoryRuleStatus.disabledUnknownCapability);
      expect(unknown.unknownCapabilities, contains('futureengine'));
      final webview = batch.resultFor('default/$webviewName')!;
      expect(webview.status,
          StreamRepositoryRuleStatus.pendingConfirmation);
      expect(webview.requiredCapabilities, contains('webview'));
      expect(webview.preview!.requiresWebview, isTrue);
      expect(webview.preview!.stateLabel, contains('WebView'));
      expect(webview.preview!.stateLabel, isNot(contains('可实播')));
      final anti = batch.resultFor('default/$antiName')!;
      expect(anti.status,
          StreamRepositoryRuleStatus.pendingConfirmation);
      expect(anti.requiredCapabilities, contains('anticrawler'));
      expect(
        const StreamRepositoryCapabilities.standard()
            .evaluate(<String>['webview', 'anticrawler'])
            .allowed,
        isTrue,
      );
      final preUnknown = batch.resultFor('default/$preUnknownName')!;
      expect(preUnknown.status,
          StreamRepositoryRuleStatus.disabledUnknownCapability);
      expect(preUnknown.unknownCapabilities, contains('mysterycapability'));
      final failed = batch.resultFor('default/$failName')!;
      expect(failed.status, StreamRepositoryRuleStatus.failed);
      expect(failed.code, 'httpError');
      expect(failed.statusCode, 404);
      expect(failed.message, contains('HTTP 404'));
      expect(batch.resultFor('default/$pageName')!.code, 'webPageDetected');
      expect(batch.resultFor('default/$pageName')!.status,
          StreamRepositoryRuleStatus.rejected);
      final redirect = batch.resultFor('default/$redirectName')!;
      expect(redirect.status, StreamRepositoryRuleStatus.failed);
      expect(redirect.code, 'unsafeRedirect');
      final bad = batch.resultFor('default/$badName')!;
      expect(bad.status, StreamRepositoryRuleStatus.rejected);
      expect(bad.code, isNotEmpty);
      expect(bad.toJson().toString().contains('run()'), isFalse);

      routes[Uri.parse('$_repoDirectory$failName.json').toString()] =
          (uri, maxBytes) async => _ok(
                uri,
                bodies[failName]!,
                headers: _jsonHeaders(),
              );
      final requestsBeforeRetry = fetcher.requests.length;
      final retried = await client.retryEntry(snapshot, 'default/$failName');
      expect(retried.status, StreamRepositoryRuleStatus.pendingConfirmation);
      expect(fetcher.requests.length, requestsBeforeRetry + 1);
      expect(fetcher.requests.last.path, '/rules/$failName.json');
    });

    test('rechecks digest before confirmation and confirms batch honestly',
        () async {
      const firstName = 'RuleConfirmA';
      const secondName = 'RuleConfirmB';
      final firstBody = jsonEncode(_k1Rule(name: firstName));
      final secondBody = jsonEncode(_k1Rule(name: secondName));
      final fetcher = _FakeFetcher(<String, _Route>{
        _repoIndex: (uri, maxBytes) async => _ok(
              uri,
              jsonEncode(<Object?>[
                _indexEntry(firstName),
                _indexEntry(secondName),
              ]),
              headers: _jsonHeaders(),
            ),
        Uri.parse('$_repoDirectory$firstName.json').toString():
            (uri, maxBytes) async =>
                _ok(uri, firstBody, headers: _jsonHeaders()),
        Uri.parse('$_repoDirectory$secondName.json').toString():
            (uri, maxBytes) async =>
                _ok(uri, secondBody, headers: _jsonHeaders()),
      });
      final client = StreamRepositoryClient(fetcher: fetcher);
      final snapshot =
          await client.loadIndex('https://repo.example.test/rules');
      final batch = await client.downloadRules(snapshot);
      final first = batch.resultFor('default/$firstName')!;
      final second = batch.resultFor('default/$secondName')!;
      expect(first.pending, isNotNull);
      expect(second.pending, isNotNull);
      expect(first.pending!.recomputeDigest(), first.digest);
      expect(first.pending!.matchesDigest(first.digest!), isTrue);
      expect(first.pending!.matchesDigest('00' * 32), isFalse);

      final wrong = client.confirmRule(
        snapshot,
        first.pending!,
        expectedDigest: '00' * 32,
      );
      expect(wrong.status, StreamRepositoryRuleStatus.rejected);
      expect(wrong.code, 'digestMismatch');
      expect(wrong.rule, isNull);
      expect(wrong.compiled, isNull);

      final confirmed = client.confirmRule(
        snapshot,
        first.pending!,
        expectedDigest: first.digest!,
      );
      expect(confirmed.status, StreamRepositoryRuleStatus.confirmed);
      expect(confirmed.code, isEmpty);
      expect(confirmed.rule, isNotNull);
      expect(confirmed.compiled, isNotNull);
      expect(confirmed.preview, isNotNull);
      expect(confirmed.livePlayable, isFalse);
      expect(confirmed.toJson()['requestHost'], 'repo.example.test');

      final mixed = client.confirmBatch(
        snapshot,
        batch,
        expectedDigests: <String, String>{
          'default/$firstName': first.digest!,
        },
      );
      expect(mixed.resultFor('default/$firstName')!.status,
          StreamRepositoryRuleStatus.confirmed);
      expect(mixed.resultFor('default/$secondName')!.status,
          StreamRepositoryRuleStatus.rejected);
      expect(mixed.resultFor('default/$secondName')!.code, 'digestMismatch');
    });

    test('enforces cancellation, timeout, per-item and whole-batch limits',
        () async {
      final entry = _indexEntry('RuleLimit');
      final indexBody = jsonEncode(<Object?>[entry]);
      final ruleBody = jsonEncode(_k1Rule(name: 'RuleLimit'));

      final cancelledFetcher = _FakeFetcher(<String, _Route>{
        _repoIndex: (uri, maxBytes) async =>
            _ok(uri, indexBody, headers: _jsonHeaders()),
      });
      final cancelledClient =
          StreamRepositoryClient(fetcher: cancelledFetcher);
      final token = StreamRequestCancellation()..cancel();
      await expectLater(
        cancelledClient.loadIndex(
          'https://repo.example.test/rules',
          cancellation: token,
        ),
        throwsA(predicate((Object? error) =>
            error is StreamRepositoryException && error.code == 'cancelled')),
      );
      expect(cancelledFetcher.requests, isEmpty);

      final timeoutCompleter = Completer<StreamRepositoryFetchResponse>();
      final timeoutFetcher = _FakeFetcher(<String, _Route>{
        _repoIndex: (uri, maxBytes) => timeoutCompleter.future,
      });
      final timeoutClient = StreamRepositoryClient(
        fetcher: timeoutFetcher,
        limits: StreamRepositoryLimits(
          timeout: const Duration(milliseconds: 30),
        ),
      );
      await expectLater(
        timeoutClient.loadIndex('https://repo.example.test/rules'),
        throwsA(predicate((Object? error) =>
            error is StreamRepositoryException && error.code == 'timeout')),
      );

      final tooBigFetcher = _FakeFetcher(<String, _Route>{
        _repoIndex: (uri, maxBytes) async =>
            _ok(uri, indexBody, headers: _jsonHeaders()),
        Uri.parse('${_repoDirectory}RuleLimit.json').toString():
            (uri, maxBytes) async =>
                _ok(uri, ruleBody, headers: _jsonHeaders()),
      });
      final tooBigClient = StreamRepositoryClient(
        fetcher: tooBigFetcher,
        limits: StreamRepositoryLimits(
          maxRuleBytes: 10,
          concurrency: 1,
        ),
      );
      final tooBigSnapshot =
          await tooBigClient.loadIndex('https://repo.example.test/rules');
      final tooBigBatch = await tooBigClient.downloadRules(tooBigSnapshot);
      expect(tooBigBatch.results.single.status,
          StreamRepositoryRuleStatus.failed);
      expect(tooBigBatch.results.single.code, 'responseTooLarge');

      final batchEntries = <Object?>[
        _indexEntry('RuleBatchA'),
        _indexEntry('RuleBatchB'),
      ];
      final batchFetcher = _FakeFetcher(<String, _Route>{
        _repoIndex: (uri, maxBytes) async => _ok(
              uri,
              jsonEncode(batchEntries),
              headers: _jsonHeaders(),
            ),
        Uri.parse('${_repoDirectory}RuleBatchA.json').toString():
            (uri, maxBytes) async => _ok(
                  uri,
                  jsonEncode(_k1Rule(name: 'RuleBatchA')),
                  headers: _jsonHeaders(),
                ),
        Uri.parse('${_repoDirectory}RuleBatchB.json').toString():
            (uri, maxBytes) async => _ok(
                  uri,
                  jsonEncode(_k1Rule(name: 'RuleBatchB')),
                  headers: _jsonHeaders(),
                ),
      });
      final batchLimitClient = StreamRepositoryClient(
        fetcher: batchFetcher,
        limits: StreamRepositoryLimits(
          maxBatchBytes: utf8.encode(jsonEncode(_k1Rule(name: 'RuleBatchA'))).length + 5,
          concurrency: 1,
        ),
      );
      final batchSnapshot =
          await batchLimitClient.loadIndex('https://repo.example.test/rules');
      final limited = await batchLimitClient.downloadRules(batchSnapshot);
      expect(limited.results.first.status,
          StreamRepositoryRuleStatus.pendingConfirmation);
      expect(limited.results.last.status, StreamRepositoryRuleStatus.failed);
      expect(limited.results.last.code, 'batchLimitExceeded');

      final cancelFetcher = _FakeFetcher(<String, _Route>{
        _repoIndex: (uri, maxBytes) async => _ok(
              uri,
              jsonEncode(<Object?>[
                _indexEntry('RuleCancelA'),
                _indexEntry('RuleCancelB'),
                _indexEntry('RuleCancelC'),
              ]),
              headers: _jsonHeaders(),
            ),
        Uri.parse('${_repoDirectory}RuleCancelA.json').toString():
            (uri, maxBytes) async => _ok(
                  uri,
                  jsonEncode(_k1Rule(name: 'RuleCancelA')),
                  headers: _jsonHeaders(),
                ),
        Uri.parse('${_repoDirectory}RuleCancelB.json').toString():
            (uri, maxBytes) async => _ok(
                  uri,
                  jsonEncode(_k1Rule(name: 'RuleCancelB')),
                  headers: _jsonHeaders(),
                ),
        Uri.parse('${_repoDirectory}RuleCancelC.json').toString():
            (uri, maxBytes) async => _ok(
                  uri,
                  jsonEncode(_k1Rule(name: 'RuleCancelC')),
                  headers: _jsonHeaders(),
                ),
      })
        ..delay = const Duration(milliseconds: 30);
      final cancelClient = StreamRepositoryClient(fetcher: cancelFetcher);
      final cancelSnapshot =
          await cancelClient.loadIndex('https://repo.example.test/rules');
      final cancelDownloadToken = StreamRequestCancellation();
      unawaited(Future<void>.delayed(
        const Duration(milliseconds: 5),
        cancelDownloadToken.cancel,
      ));
      final cancelledBatch = await cancelClient.downloadRules(
        cancelSnapshot,
        cancellation: cancelDownloadToken,
      );
      expect(
        cancelledBatch.results
            .every((result) => result.status == StreamRepositoryRuleStatus.notFetched),
        isTrue,
      );
      expect(
        cancelledBatch.results.every((result) => result.code == 'cancelled'),
        isTrue,
      );
    });
  });

  group('loopback repository security', () {
    test('blocks A-B-A and directory escapes with zero forbidden hits',
        () async {
      final aHits = <String, int>{};
      final bHits = <String, int>{};
      var aForbidden = 0;
      var bTotal = 0;
      late HttpServer serverA;
      late HttpServer serverB;
      const allowedA = <String>{
        '/repo/index.json',
        '/repo/Good.json',
        '/repo/Chain.json',
        '/repo/SameRepo.json',
        '/repo/OtherPort.json',
        '/repo/Traversal.json',
      };
      final indexEntries = <Object?>[
        _indexEntry('Good'),
        _indexEntry('Chain'),
        _indexEntry('SameRepo'),
        _indexEntry('OtherPort'),
        _indexEntry('Traversal'),
      ];
      serverA = await _serveLoopback((request) async {
        final path = request.uri.path;
        aHits[path] = (aHits[path] ?? 0) + 1;
        if (!allowedA.contains(path)) aForbidden += 1;
        if (path == '/repo/index.json') {
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode(indexEntries));
        } else if (path == '/repo/Good.json') {
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode(_k1Rule(name: 'Good')));
        } else if (path == '/repo/Chain.json') {
          request.response.statusCode = 302;
          request.response.headers.set(
            'location',
            'http://127.0.0.1:${serverB.port}/b',
          );
        } else if (path == '/repo/SameRepo.json') {
          request.response.statusCode = 302;
          request.response.headers.set('location', '/other/SameRepo.json');
        } else if (path == '/repo/OtherPort.json') {
          request.response.statusCode = 302;
          request.response.headers.set(
            'location',
            'http://127.0.0.1:${serverB.port}/repo/OtherPort.json',
          );
        } else if (path == '/repo/Traversal.json') {
          request.response.statusCode = 302;
          request.response.headers.set(
            'location',
            '/repo/%2e%2e/other/secret.json',
          );
        } else if (path == '/repo/after') {
          request.response.write('after');
        } else {
          request.response.statusCode = 404;
        }
        await request.response.close();
      });
      serverB = await _serveLoopback((request) async {
        final path = request.uri.path;
        bTotal += 1;
        bHits[path] = (bHits[path] ?? 0) + 1;
        if (path == '/b') {
          request.response.statusCode = 302;
          request.response.headers.set(
            'location',
            'http://127.0.0.1:${serverA.port}/repo/after',
          );
        } else {
          request.response.write('forbidden');
        }
        await request.response.close();
      });
      final transport = _loopbackRepositoryTransport();
      final client = StreamRepositoryClient(
        fetcher: StreamTransportRepositoryFetcher(transport),
        limits: StreamRepositoryLimits(timeout: const Duration(seconds: 2)),
      );
      final location = StreamRepositoryLocation.isolatedLoopbackForTesting(
        Uri.parse('http://127.0.0.1:${serverA.port}/repo/'),
      );
      final snapshot = await client.loadIndexLocation(location);
      final batch = await client.downloadRules(snapshot);

      expect(batch.resultFor('default/Good')!.status,
          StreamRepositoryRuleStatus.pendingConfirmation);
      for (final name in const <String>[
        'Chain',
        'SameRepo',
        'OtherPort',
        'Traversal',
      ]) {
        final result = batch.resultFor('default/$name')!;
        expect(result.status, StreamRepositoryRuleStatus.failed, reason: name);
        expect(result.code, 'blockedRedirect', reason: name);
      }
      expect(aHits['/repo/after'] ?? 0, 0);
      expect(aHits['/other/SameRepo.json'] ?? 0, 0);
      expect(aForbidden, 0);
      expect(bTotal, 0);
      expect(bHits, isEmpty);
      transport.close();
    });

    test('stops gzip bombs for rule and index responses', () async {
      final hits = <String, int>{};
      final ruleJson = jsonEncode(_k1Rule(name: 'Bomb'));
      final server = await _serveLoopback((request) async {
        final path = request.uri.path;
        hits[path] = (hits[path] ?? 0) + 1;
        if (path == '/repo/index.json') {
          request.response.headers.contentType = ContentType.json;
          request.response.write(
            jsonEncode(<Object?>[_indexEntry('Bomb')]),
          );
        } else if (path == '/repo/Bomb.json') {
          request.response.headers.set('content-encoding', 'gzip');
          request.response.headers.contentType = ContentType.json;
          request.response.add(
            gzip.encode(utf8.encode('$ruleJson${' ' * 100000}')),
          );
        } else if (path == '/bomb/index.json') {
          request.response.headers.set('content-encoding', 'gzip');
          request.response.headers.contentType = ContentType.json;
          request.response.add(
            gzip.encode(utf8.encode('{"x":"${'x' * 100000}"}')),
          );
        } else {
          request.response.statusCode = 404;
        }
        await request.response.close();
      });
      final transport = _loopbackRepositoryTransport();
      final client = StreamRepositoryClient(
        fetcher: StreamTransportRepositoryFetcher(transport),
        limits: StreamRepositoryLimits(
          maxIndexBytes: 512,
          maxRuleBytes: 256,
          timeout: const Duration(seconds: 2),
        ),
      );
      final location = StreamRepositoryLocation.isolatedLoopbackForTesting(
        Uri.parse('http://127.0.0.1:${server.port}/repo/'),
      );
      final snapshot = await client.loadIndexLocation(location);
      final batch = await client.downloadRules(snapshot);
      expect(batch.results.single.status, StreamRepositoryRuleStatus.failed);
      expect(batch.results.single.code, 'responseTooLarge');
      expect(hits['/repo/Bomb.json'], 1);

      final bombLocation =
          StreamRepositoryLocation.isolatedLoopbackForTesting(
        Uri.parse('http://127.0.0.1:${server.port}/bomb/'),
      );
      await expectLater(
        client.loadIndexLocation(bombLocation),
        throwsA(predicate((Object? error) =>
            error is StreamRepositoryException &&
            error.code == 'responseTooLarge')),
      );
      expect(hits['/bomb/index.json'], 1);
      transport.close();
    });

    test('cancellation, batch budget, and revocation stop loopback fetches',
        () async {
      final hits = <String, int>{};
      final bHits = <String, int>{};
      final reached = Completer<void>();
      final ruleA = jsonEncode(_k1Rule(name: 'LimitA'));
      final ruleB = jsonEncode(_k1Rule(name: 'LimitB'));
      final serverA = await _serveLoopback((request) async {
        final path = request.uri.path;
        hits[path] = (hits[path] ?? 0) + 1;
        if (path == '/repo/index.json') {
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode(<Object?>[
            _indexEntry('LimitA'),
            _indexEntry('LimitB'),
            _indexEntry('Slow'),
          ]));
        } else if (path == '/repo/LimitA.json') {
          request.response.headers.contentType = ContentType.json;
          request.response.write(ruleA);
        } else if (path == '/repo/LimitB.json') {
          request.response.headers.contentType = ContentType.json;
          request.response.write(ruleB);
        } else if (path == '/repo/Slow.json') {
          if (!reached.isCompleted) reached.complete();
          await Future<void>.delayed(const Duration(milliseconds: 250));
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode(_k1Rule(name: 'Slow')));
        } else {
          request.response.statusCode = 404;
        }
        await request.response.close();
      });
      final serverB = await _serveLoopback((request) async {
        bHits[request.uri.path] = (bHits[request.uri.path] ?? 0) + 1;
        request.response.write('forbidden');
        await request.response.close();
      });

      final budget = utf8.encode(ruleA).length + 5;
      final transport = _loopbackRepositoryTransport();
      final client = StreamRepositoryClient(
        fetcher: StreamTransportRepositoryFetcher(transport),
        limits: StreamRepositoryLimits(
          maxBatchBytes: budget,
          concurrency: 1,
          timeout: const Duration(seconds: 2),
        ),
      );
      final location = StreamRepositoryLocation.isolatedLoopbackForTesting(
        Uri.parse('http://127.0.0.1:${serverA.port}/repo/'),
      );
      final snapshot = await client.loadIndexLocation(location);
      final batch = await client.downloadRules(
        snapshot,
        keys: const <String>{'default/LimitA', 'default/LimitB'},
      );
      expect(batch.results.first.status,
          StreamRepositoryRuleStatus.pendingConfirmation);
      expect(batch.results.last.status, StreamRepositoryRuleStatus.failed);
      expect(batch.results.last.code, 'batchLimitExceeded');
      expect(batch.totalBytes, lessThanOrEqualTo(budget));

      final cancelToken = StreamRequestCancellation();
      final pendingCancel = client.downloadRules(
        snapshot,
        keys: const <String>{'default/Slow'},
        cancellation: cancelToken,
      );
      await reached.future.timeout(const Duration(seconds: 2));
      cancelToken.cancel();
      final cancelled =
          await pendingCancel.timeout(const Duration(seconds: 2));
      expect(cancelled.results.single.status,
          StreamRepositoryRuleStatus.notFetched);
      expect(cancelled.results.single.code, 'cancelled');
      expect(hits['/repo/Slow.json'], 1);

      final goodBeforeRevoke = batch.results.first;
      final pending = goodBeforeRevoke.pending!;
      client.revoke(snapshot);
      final retried = await client.retryEntry(snapshot, 'default/LimitA');
      expect(retried.status, StreamRepositoryRuleStatus.notFetched);
      expect(retried.code, 'revoked');
      final revokedDownload = await client.downloadRules(
        snapshot,
        keys: const <String>{'default/LimitA'},
      );
      expect(revokedDownload.results.single.status,
          StreamRepositoryRuleStatus.notFetched);
      expect(revokedDownload.results.single.code, 'revoked');
      final revokedConfirm = client.confirmRule(
        snapshot,
        pending,
        expectedDigest: pending.digest,
      );
      expect(revokedConfirm.status, StreamRepositoryRuleStatus.rejected);
      expect(revokedConfirm.code, 'revoked');
      await expectLater(
        client.loadIndexLocation(location),
        throwsA(predicate((Object? error) =>
            error is StreamRepositoryException && error.code == 'revoked')),
      );
      expect(hits['/repo/LimitA.json'], 1);
      expect(hits['/repo/index.json'], 1);
      expect(bHits, isEmpty);
      // Keep the second loopback endpoint alive for the zero-hit assertion.
      expect(serverB.port, greaterThan(0));
      transport.close();
    });
  });
}

bool urlsafe(Uri uri) =>
    !uri.hasFragment &&
    uri.userInfo.isEmpty &&
    (uri.pathSegments.every((segment) => segment != '.' && segment != '..'));
