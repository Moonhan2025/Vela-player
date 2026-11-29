// Controlled baseline + contract coverage for "partial / fast-source-first"
// danmaku search results. Every endpoint is a 127.0.0.1 HttpServer; no real
// proxy or internet access is involved.
//
// Baseline tests (group "baseline") characterise the pre-existing behaviour:
// `searchAnime` only resolves after every endpoint settles, so a fast local
// sidecar's batch is held back by a wedged peer until its per-request timeout.
// They are expected to be rewritten together with the auto-match local-first
// pipeline (matchAndFetch), never silently relaxed.
// Contract tests (group "onPartialResults") pin the additive streaming
// callback that lets an early batch be consumed without changing the final
// aggregated list or its configured-endpoint ordering.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';

void main() {
  group('baseline: fast-source batch is blocked by a slow peer', () {
    test('searchAnime resolves only after the wedged peer times out', () async {
      final fast = await _startServer(_searchApi);
      final hang = await _startServer((request) {
        // Accept the connection and never answer.
      });
      addTearDown(() async {
        await fast.close();
        await hang.close();
      });

      final client = DanmuApiSidecarClient(
        baseEndpoint: fast.endpoint,
        serverEndpoints: <DanmuServer>[(url: hang.endpoint, label: 'hang')],
        searchRequestTimeout: const Duration(milliseconds: 1200),
        searchDeadline: const Duration(seconds: 5),
        circuitFailureThreshold: 10,
      );
      addTearDown(client.dispose);

      final watch = Stopwatch()..start();
      final results = await client.searchAnime('Koori');
      watch.stop();

      final fastRespondedAt = fast.firstResponseAt;
      expect(fastRespondedAt, isNotNull);
      final fastLatency = _gapMs(fastRespondedAt!, watch);
      final returnLatency = watch.elapsedMilliseconds;

      // Baseline evidence: the fast endpoint answered within a few ms but the
      // aggregate future only completed at the wedged peer's timeout.
      // ignore: avoid_print
      print(
        'BASELINE searchAnime fast=${fastLatency}ms '
        'return=${returnLatency}ms gap=${returnLatency - fastLatency}ms',
      );

      expect(results, hasLength(1));
      expect(results.single.serverUrl, fast.endpoint);
      expect(returnLatency - fastLatency, greaterThan(700));
      expect(returnLatency, lessThan(2600));
    });

    test('searchAnime is fast when every endpoint answers', () async {
      final first = await _startServer(_searchApi);
      final second = await _startServer(_searchApi);
      addTearDown(() async {
        await first.close();
        await second.close();
      });

      final client = DanmuApiSidecarClient(
        baseEndpoint: first.endpoint,
        serverEndpoints: <DanmuServer>[(url: second.endpoint, label: 'second')],
        searchRequestTimeout: const Duration(milliseconds: 1200),
        searchDeadline: const Duration(seconds: 5),
        circuitFailureThreshold: 10,
      );
      addTearDown(client.dispose);

      final watch = Stopwatch()..start();
      final results = await client.searchAnime('Koori');
      watch.stop();

      expect(results, hasLength(2));
      expect(watch.elapsedMilliseconds, lessThan(800));
    });

    test('matchAndFetch discovery waits for the wedged peer too', () async {
      final fast = await _startServer(_fastDanmakuApi);
      final hang = await _startServer((request) {});
      addTearDown(() async {
        await fast.close();
        await hang.close();
      });

      final client = DanmuApiSidecarClient(
        baseEndpoint: fast.endpoint,
        serverEndpoints: <DanmuServer>[(url: hang.endpoint, label: 'hang')],
        // Discovery gets 3/4 of matchDeadline (1.5 s here); the fast server
        // has verified candidates after a few ms but still waits for it.
        searchRequestTimeout: const Duration(seconds: 10),
        matchRequestTimeout: const Duration(seconds: 10),
        episodeRequestTimeout: const Duration(milliseconds: 500),
        commentRequestTimeout: const Duration(milliseconds: 500),
        matchDeadline: const Duration(seconds: 2),
        circuitFailureThreshold: 10,
      );
      addTearDown(client.dispose);

      final watch = Stopwatch()..start();
      final result = await client.matchAndFetch(
        sourceId: 'danmu_api',
        fileName: 'Koori.mkv',
        fallbackTitle: 'Koori',
        fallbackEpisodeNumber: 2,
      );
      watch.stop();

      final searchRespondedAt = fast.firstResponseAt;
      expect(searchRespondedAt, isNotNull);
      final searchLatency = _gapMs(searchRespondedAt!, watch);

      // ignore: avoid_print
      print(
        'BASELINE matchAndFetch firstSearchResponse=${searchLatency}ms '
        'return=${watch.elapsedMilliseconds}ms '
        'gap=${watch.elapsedMilliseconds - searchLatency}ms',
      );

      expect(result, isNotNull);
      expect(result!.episodeId, 1002);
      expect(watch.elapsedMilliseconds - searchLatency, greaterThan(1000));
    });
  });

  group('onPartialResults contract', () {
    test('emits the fast batch before the slow peer settles', () async {
      final fast = await _startServer(_searchApi);
      final hang = await _startServer((request) {});
      addTearDown(() async {
        await fast.close();
        await hang.close();
      });

      final client = DanmuApiSidecarClient(
        baseEndpoint: fast.endpoint,
        serverEndpoints: <DanmuServer>[(url: hang.endpoint, label: 'hang')],
        searchRequestTimeout: const Duration(milliseconds: 1200),
        searchDeadline: const Duration(seconds: 5),
        circuitFailureThreshold: 10,
      );
      addTearDown(client.dispose);

      final emissions = <_Emission>[];
      final watch = Stopwatch()..start();
      final results = await client.searchAnime(
        'Koori',
        onPartialResults: (batch) => emissions.add(
          _Emission(watch.elapsedMilliseconds, batch),
        ),
      );
      watch.stop();

      // ignore: avoid_print
      print(
        'PARTIAL searchAnime emissions=${emissions.length} '
        'first=${emissions.isEmpty ? '-' : '${emissions.first.atMs}ms'} '
        'return=${watch.elapsedMilliseconds}ms',
      );

      expect(emissions, hasLength(1));
      expect(emissions.single.results.map((r) => r.serverUrl), <String>[
        fast.endpoint,
      ]);
      expect(emissions.single.results.single.bangumiId, 'fast-1');
      // The batch is usable roughly an order of magnitude earlier than the
      // aggregate future that still waits for the wedged endpoint.
      expect(emissions.single.atMs, lessThan(600));
      expect(emissions.single.atMs, lessThan(watch.elapsedMilliseconds - 500));

      // Final aggregation stays complete and keeps configured order.
      expect(results.map((r) => '${r.serverUrl}|${r.bangumiId}'), <String>[
        '${fast.endpoint}|fast-1',
      ]);
    });

    test('keeps configured order in the return value and never duplicates',
        () async {
      final first = await _startServer(_searchApi);
      final second = await _startServer(
        (request) => _json(
          request,
          '{"animes":['
          '{"bangumiId":"fast-1","animeTitle":"Koori"},'
          '{"bangumiId":"fast-1","animeTitle":"Koori duplicate"},'
          '{"bangumiId":"second-1","animeTitle":"Koori 2"}]}',
        ),
      );
      addTearDown(() async {
        await first.close();
        await second.close();
      });

      final client = DanmuApiSidecarClient(
        baseEndpoint: first.endpoint,
        serverEndpoints: <DanmuServer>[(url: second.endpoint, label: 'second')],
        searchRequestTimeout: const Duration(milliseconds: 500),
        searchDeadline: const Duration(seconds: 2),
        circuitFailureThreshold: 10,
      );
      addTearDown(client.dispose);

      final emittedKeys = <String>[];
      final results = await client.searchAnime(
        'Koori',
        onPartialResults: (batch) {
          for (final result in batch) {
            emittedKeys.add('${result.serverUrl}|${result.bangumiId}');
          }
        },
      );

      // One emission per answering endpoint, deduped within that endpoint;
      // same bangumiId on another server stays distinct (existing semantics).
      // Emission order between two equally fast endpoints is completion
      // order, so only the multiset is asserted here.
      expect(emittedKeys, hasLength(3));
      expect(emittedKeys.toSet(), <String>{
        '${first.endpoint}|fast-1',
        '${second.endpoint}|fast-1',
        '${second.endpoint}|second-1',
      });

      // Return value keeps configured endpoint order and duplicates nothing.
      final returnedKeys = results
          .map((r) => '${r.serverUrl}|${r.bangumiId}')
          .toList(growable: false);
      expect(returnedKeys, <String>[
        '${first.endpoint}|fast-1',
        '${second.endpoint}|fast-1',
        '${second.endpoint}|second-1',
      ]);
      expect(returnedKeys.toSet(), emittedKeys.toSet());
    });

    test('failed, skipped and deadline-expired endpoints emit nothing',
        () async {
      final healthy = await _startServer(_searchApi);
      final broken = await _startServer(
        (request) => _json(request, '{}', status: 500),
      );
      final hang = await _startServer((request) {});
      addTearDown(() async {
        await healthy.close();
        await broken.close();
        await hang.close();
      });

      final client = DanmuApiSidecarClient(
        baseEndpoint: healthy.endpoint,
        serverEndpoints: <DanmuServer>[
          (url: broken.endpoint, label: 'broken'),
          (url: hang.endpoint, label: 'hang'),
        ],
        searchRequestTimeout: const Duration(seconds: 10),
        searchDeadline: const Duration(milliseconds: 400),
        circuitFailureThreshold: 3,
        circuitCooldown: const Duration(seconds: 30),
      );
      addTearDown(client.dispose);

      final emittedKeys = <String>[];
      final results = await client.searchAnime(
        'Koori',
        onPartialResults: (batch) {
          emittedKeys.addAll(
            batch.map((r) => '${r.serverUrl}|${r.bangumiId}'),
          );
        },
      );

      // The wedged endpoint is cut by the deadline; nothing from the 500
      // endpoint; the healthy endpoint's batch is the only emission.
      expect(emittedKeys, <String>['${healthy.endpoint}|fast-1']);
      expect(results, hasLength(1));
      expect(results.single.serverUrl, healthy.endpoint);
    });

    test('a throwing callback cannot break the fan-out', () async {
      final fast = await _startServer(_searchApi);
      addTearDown(fast.close);

      final client = DanmuApiSidecarClient(
        baseEndpoint: fast.endpoint,
        searchRequestTimeout: const Duration(milliseconds: 300),
        searchDeadline: const Duration(seconds: 2),
      );
      addTearDown(client.dispose);

      final results = await client.searchAnime(
        'Koori',
        onPartialResults: (batch) => throw StateError('ui callback bug'),
      );

      expect(results, hasLength(1));
      expect(results.single.serverUrl, fast.endpoint);
    });

    test('is not emitted for empty keywords or breaker-open endpoints',
        () async {
      var healthy = false;
      final server = await _startServer((request) {
        if (!healthy) {
          _json(request, '{}', status: 500);
          return;
        }
        _searchApi(request);
      });
      addTearDown(server.close);

      final client = DanmuApiSidecarClient(
        baseEndpoint: server.endpoint,
        searchRequestTimeout: const Duration(milliseconds: 200),
        searchDeadline: const Duration(seconds: 2),
        circuitFailureThreshold: 2,
        circuitCooldown: const Duration(milliseconds: 150),
      );
      addTearDown(client.dispose);

      var batches = 0;
      expect(
        await client.searchAnime('  ', onPartialResults: (batch) => batches++),
        isEmpty,
      );
      expect(batches, 0);

      for (var i = 0; i < 2; i++) {
        await client.searchAnime(
          'Koori',
          onPartialResults: (batch) => batches++,
        );
      }
      expect(client.isServerCircuitOpen(server.endpoint), isTrue);
      expect(batches, 0);

      // Open circuit: skipped, so still no emission.
      expect(
        await client.searchAnime(
          'Koori',
          onPartialResults: (batch) => batches++,
        ),
        isEmpty,
      );
      expect(batches, 0);

      // Recovery emits again once the half-open probe closes the breaker.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      healthy = true;
      final recovered = await client.searchAnime(
        'Koori',
        onPartialResults: (batch) => batches++,
      );
      expect(recovered, hasLength(1));
      expect(batches, 1);
    });

    test('single-target search emits exactly one batch', () async {
      final first = await _startServer(_searchApi);
      final second = await _startServer(_searchApi);
      addTearDown(() async {
        await first.close();
        await second.close();
      });

      final client = DanmuApiSidecarClient(
        baseEndpoint: first.endpoint,
        serverEndpoints: <DanmuServer>[(url: second.endpoint, label: 'second')],
        searchRequestTimeout: const Duration(milliseconds: 300),
        searchDeadline: const Duration(seconds: 2),
      );
      addTearDown(client.dispose);

      final batches = <List<DanmuAnimeSearchResult>>[];
      final results = await client.searchAnime(
        'Koori',
        server: second.endpoint,
        onPartialResults: batches.add,
      );

      expect(batches, hasLength(1));
      expect(batches.single.map((r) => r.serverUrl), <String>[
        second.endpoint,
      ]);
      expect(results.map((r) => r.serverUrl), <String>[second.endpoint]);
      expect(first.requestCount, 0);
    });
  });
}

/// Stopwatch-relative timestamp of one emitted batch.
class _Emission {
  const _Emission(this.atMs, this.results);

  final int atMs;
  final List<DanmuAnimeSearchResult> results;
}

int _gapMs(DateTime timestamp, Stopwatch watch) {
  // Both sides run in-process; DateTime.now() is only used for coarse
  // cross-source ordering while the Stopwatch owns the reported latency.
  final now = DateTime.now();
  final sinceStamp = now.difference(timestamp).inMilliseconds;
  return watch.elapsedMilliseconds - sinceStamp;
}

void _searchApi(HttpRequest request) {
  if (request.uri.path.endsWith('/api/v2/search/anime')) {
    _json(
      request,
      '{"animes":[{"bangumiId":"fast-1","animeTitle":"Koori","episodeCount":12}]}',
    );
    return;
  }
  _json(request, '{}', status: 404);
}

void _fastDanmakuApi(HttpRequest request) {
  final path = request.uri.path;
  if (path.endsWith('/api/v2/search/anime')) {
    _json(
      request,
      '{"animes":[{"bangumiId":"fast-1","animeTitle":"Koori","episodeCount":12}]}',
    );
    return;
  }
  if (path.endsWith('/api/v2/bangumi/fast-1')) {
    final episodes = List<String>.generate(
      12,
      (i) =>
          '{"episodeId":${1001 + i},"episodeNumber":"${i + 1}",'
          '"episodeTitle":"第${i + 1}话"}',
    ).join(',');
    _json(request, '{"bangumi":{"episodes":[$episodes]}}');
    return;
  }
  if (path.endsWith('/api/v2/comment/1002')) {
    _json(
      request,
      '{"comments":[{"p":"1.0,1,16777215","m":"ok-a"},'
      '{"p":"2.0,1,16777215","m":"ok-b"}]}',
    );
    return;
  }
  _json(request, '{"comments":[]}');
}

void _json(HttpRequest request, String body, {int status = 200}) {
  try {
    request.response.statusCode = status;
    request.response.headers.contentType = ContentType(
      'application',
      'json',
      charset: 'utf-8',
    );
    request.response.write(jsonEncode(jsonDecode(body)));
    unawaited(request.response.close());
  } catch (_) {
    // The client may already have timed out and closed the connection.
  }
}

Future<_TestServer> _startServer(
  FutureOr<void> Function(HttpRequest request) handler,
) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final testServer = _TestServer(server);
  server.listen((request) async {
    testServer.recordRequest(request.uri);
    try {
      await handler(request);
      testServer.recordResponse();
    } catch (_) {
      // Best-effort test server; a reset socket is expected after a timeout.
    }
  });
  return testServer;
}

class _TestServer {
  _TestServer(this._server);

  final HttpServer _server;
  final List<Uri> _requests = <Uri>[];
  final List<DateTime> _requestTimes = <DateTime>[];
  DateTime? _firstResponseAt;

  int get port => _server.port;

  String get endpoint => 'http://127.0.0.1:${_server.port}/87654321';

  int get requestCount => _requests.length;

  DateTime? get firstResponseAt => _firstResponseAt;

  void recordRequest(Uri uri) {
    _requests.add(uri);
    _requestTimes.add(DateTime.now());
  }

  void recordResponse() {
    _firstResponseAt ??= DateTime.now();
  }

  Future<void> close() => _server.close(force: true);
}