// Controlled local-only deadline / fan-out / circuit-breaker coverage for
// DanmuApiSidecarClient. Every endpoint is a 127.0.0.1 HttpServer; no real
// proxy or internet access is involved. The manual default-timeout measurement
// is skipped unless VELA_SIDECAR_TIMING=1 is set.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';

void main() {
  test('searchAnime fans out in parallel, bounds a wedged peer and keeps the fast result', () async {
    final hangA = await _startServer((request) {
      // Accept the connection and never answer.
    });
    final hangB = await _startServer((request) {});
    final fast = await _startServer((request) => _jsonApi(request));
    addTearDown(() async {
      await hangA.close();
      await hangB.close();
      await fast.close();
    });

    final client = DanmuApiSidecarClient(
      baseEndpoint: hangA.endpoint,
      serverEndpoints: <DanmuServer>[
        (url: hangB.endpoint, label: 'hang-b'),
        (url: fast.endpoint, label: 'fast'),
      ],
      searchRequestTimeout: const Duration(milliseconds: 300),
      searchDeadline: const Duration(seconds: 5),
      circuitFailureThreshold: 10,
      circuitCooldown: const Duration(seconds: 5),
    );
    addTearDown(client.dispose);

    final watch = Stopwatch()..start();
    final results = await client.searchAnime('Koori');
    watch.stop();

    expect(results, hasLength(1));
    expect(results.single.serverUrl, fast.endpoint);
    expect(hangA.requestCount, 1);
    expect(hangB.requestCount, 1);
    expect(fast.requestCount, 1);

    // Serial fan-out would only reach hangB after hangA's 300 ms timeout. The
    // third endpoint is also queried while both hangs are still in flight.
    expect(_arrivalGapMs(hangA, hangB), lessThan(200));
    expect(watch.elapsedMilliseconds, lessThan(900));
  });

  test('searchAnime caps the whole fan-out at the injected deadline', () async {
    final servers = <_TestServer>[];
    for (var i = 0; i < 3; i++) {
      servers.add(await _startServer((request) {}));
    }
    addTearDown(() async {
      for (final server in servers) {
        await server.close();
      }
    });

    final client = DanmuApiSidecarClient(
      baseEndpoint: servers[0].endpoint,
      serverEndpoints: <DanmuServer>[
        (url: servers[1].endpoint, label: 's1'),
        (url: servers[2].endpoint, label: 's2'),
      ],
      searchRequestTimeout: const Duration(seconds: 10),
      searchDeadline: const Duration(milliseconds: 250),
      circuitFailureThreshold: 10,
    );
    addTearDown(client.dispose);

    final watch = Stopwatch()..start();
    final results = await client.searchAnime('Koori');
    watch.stop();

    expect(results, isEmpty);
    expect(watch.elapsedMilliseconds, lessThan(1000));
    for (final server in servers) {
      expect(server.requestCount, 1);
    }
  });

  test(
    'searchAnime preserves configured order and dedupes within one server',
    () async {
      final first = await _startServer(
        (request) => _jsonApi(
          request,
          body:
              '{"animes":['
              '{"bangumiId":"1","animeTitle":"Koori"},'
              '{"bangumiId":"1","animeTitle":"Koori duplicate"},'
              '{"bangumiId":"2","animeTitle":"Koori 2"}]}',
        ),
      );
      final second = await _startServer(
        (request) => _jsonApi(
          request,
          body:
              '{"animes":['
              '{"bangumiId":"1","animeTitle":"Koori"},'
              '{"bangumiId":"3","animeTitle":"Koori 3"}]}',
        ),
      );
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

      final results = await client.searchAnime('Koori');

      // Same bangumiId on different servers stays distinct; duplicate ids from
      // one server collapse; ordering follows the configured endpoint order.
      expect(results.map((r) => '${r.serverUrl}|${r.bangumiId}'), <String>[
        '${first.endpoint}|1',
        '${first.endpoint}|2',
        '${second.endpoint}|1',
        '${second.endpoint}|3',
      ]);
    },
  );

  test(
    'matchAndFetch maps the episode and uses the fast server while peers hang',
    () async {
      final hangA = await _startServer((request) {});
      final hangB = await _startServer((request) {});
      final fast = await _startServer((request) => _fastDanmakuApi(request));
      addTearDown(() async {
        await hangA.close();
        await hangB.close();
        await fast.close();
      });

      final client = DanmuApiSidecarClient(
        baseEndpoint: hangA.endpoint,
        serverEndpoints: <DanmuServer>[
          (url: hangB.endpoint, label: 'hang-b'),
          (url: fast.endpoint, label: 'fast'),
        ],
        searchRequestTimeout: const Duration(milliseconds: 500),
        matchRequestTimeout: const Duration(milliseconds: 500),
        episodeRequestTimeout: const Duration(milliseconds: 500),
        commentRequestTimeout: const Duration(milliseconds: 500),
        matchDeadline: const Duration(seconds: 5),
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

      expect(result, isNotNull);
      expect(result!.episodeId, 1002);
      expect(result.comments.map((c) => c.text), <String>['ok-a', 'ok-b']);
      expect(result.serverUrl, fast.endpoint);

      // Serial "title x server" search would spend 500 ms per hung endpoint
      // before touching the fast one (>= 1000 ms just for the search phase).
      expect(_arrivalGapMs(hangA, hangB), lessThan(200));
      expect(watch.elapsedMilliseconds, lessThan(900));
      expect(hangA.requestCount, 1);
      expect(hangB.requestCount, 1);
      expect(fast.requestCount, 3); // search + bangumi + comment
    },
  );

  test('matchAndFetch keeps healthy candidates when discovery budget is nearly exhausted', () async {
    final hang = await _startServer((request) {});
    final fast = await _startServer((request) => _fastDanmakuApi(request));
    addTearDown(() async {
      await hang.close();
      await fast.close();
    });

    final client = DanmuApiSidecarClient(
      baseEndpoint: hang.endpoint,
      serverEndpoints: <DanmuServer>[(url: fast.endpoint, label: 'fast')],
      // Discovery is capped below the 800 ms total budget, so the fast
      // server's candidates still get time to resolve episodes/comments.
      searchRequestTimeout: const Duration(seconds: 10),
      matchRequestTimeout: const Duration(seconds: 10),
      episodeRequestTimeout: const Duration(milliseconds: 500),
      commentRequestTimeout: const Duration(milliseconds: 500),
      matchDeadline: const Duration(milliseconds: 800),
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

    expect(result, isNotNull);
    expect(result!.episodeId, 1002);
    expect(watch.elapsedMilliseconds, lessThan(1500));
    expect(hang.requestCount, 1);
  });

  test(
    'matchAndFetch returns null within the deadline when every endpoint hangs',
    () async {
      final first = await _startServer((request) {});
      final second = await _startServer((request) {});
      addTearDown(() async {
        await first.close();
        await second.close();
      });

      final client = DanmuApiSidecarClient(
        baseEndpoint: first.endpoint,
        serverEndpoints: <DanmuServer>[(url: second.endpoint, label: 'second')],
        searchRequestTimeout: const Duration(seconds: 10),
        matchRequestTimeout: const Duration(seconds: 10),
        matchDeadline: const Duration(milliseconds: 300),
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

      expect(result, isNull);
      expect(watch.elapsedMilliseconds, lessThan(1000));
      expect(first.requestCount, 1);
      expect(second.requestCount, 1);
    },
  );

  test('matchAndFetch runs the hash fallback in parallel when no episode hint is given', () async {
    final hangA = await _startServer((request) {});
    final hangB = await _startServer((request) {});
    final fast = await _startServer((request) {
      if (request.uri.path.endsWith('/api/v2/match')) {
        _json(
          request,
          '{"isMatched":true,"matches":['
          '{"episodeId":77,"animeTitle":"Koori","episodeTitle":"第2话"}]}',
        );
        return;
      }
      if (request.uri.path.endsWith('/api/v2/comment/77')) {
        _json(
          request,
          '{"comments":[{"p":"3.0,1,16777215","m":"hash-match"}]}',
        );
        return;
      }
      _json(request, '{}', status: 404);
    });
    addTearDown(() async {
      await hangA.close();
      await hangB.close();
      await fast.close();
    });

    final client = DanmuApiSidecarClient(
      baseEndpoint: hangA.endpoint,
      serverEndpoints: <DanmuServer>[
        (url: hangB.endpoint, label: 'hang-b'),
        (url: fast.endpoint, label: 'fast'),
      ],
      matchRequestTimeout: const Duration(milliseconds: 400),
      commentRequestTimeout: const Duration(milliseconds: 400),
      matchDeadline: const Duration(seconds: 5),
      circuitFailureThreshold: 10,
    );
    addTearDown(client.dispose);

    final watch = Stopwatch()..start();
    final result = await client.matchAndFetch(
      sourceId: 'danmu_api',
      fileName: 'Koori.mkv',
      fileHash16Mb: 'aa',
      fallbackTitle: 'Koori',
    );
    watch.stop();

    expect(result, isNotNull);
    expect(result!.episodeId, 77);
    expect(result.comments.single.text, 'hash-match');
    expect(_arrivalGapMs(hangA, hangB), lessThan(200));
    expect(watch.elapsedMilliseconds, lessThan(900));
  });

  test('per-server breaker opens, skips, half-opens after cooldown and resets on success', () async {
    var healthy = false;
    final server = await _startServer((request) {
      if (!healthy) {
        _json(request, '{}', status: 500);
        return;
      }
      _jsonApi(request);
    });
    addTearDown(server.close);

    final client = DanmuApiSidecarClient(
      baseEndpoint: server.endpoint,
      searchRequestTimeout: const Duration(milliseconds: 300),
      searchDeadline: const Duration(seconds: 2),
      circuitFailureThreshold: 2,
      circuitCooldown: const Duration(milliseconds: 150),
    );
    addTearDown(client.dispose);

    expect(await client.searchAnime('Koori'), isEmpty);
    expect(await client.searchAnime('Koori'), isEmpty);
    expect(server.requestCount, 2);
    expect(client.isServerCircuitOpen(server.endpoint), isTrue);

    // Open circuit: the third call is skipped without touching the endpoint.
    final skippedWatch = Stopwatch()..start();
    expect(await client.searchAnime('Koori'), isEmpty);
    skippedWatch.stop();
    expect(server.requestCount, 2);
    expect(skippedWatch.elapsedMilliseconds, lessThan(100));

    // Cooldown elapsed: exactly one half-open probe is allowed and success
    // closes the circuit again.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    healthy = true;
    final recovered = await client.searchAnime('Koori');
    expect(recovered, hasLength(1));
    expect(server.requestCount, 3);
    expect(client.isServerCircuitOpen(server.endpoint), isFalse);

    // Success reset the failure counter: two fresh failures are needed again.
    healthy = false;
    expect(await client.searchAnime('Koori'), isEmpty);
    expect(await client.searchAnime('Koori'), isEmpty);
    expect(server.requestCount, 5);
    expect(client.isServerCircuitOpen(server.endpoint), isTrue);
    expect(await client.searchAnime('Koori'), isEmpty);
    expect(server.requestCount, 5);
  });

  test(
    'ensureSidecarAvailable clears a breaker tripped during cold start',
    () async {
      var healthy = false;
      final server = await _startServer((request) {
        if (request.uri.path.endsWith('/api/v2/favorite/list')) {
          _json(request, '{"favorites":[]}');
          return;
        }
        if (!healthy) {
          _json(request, '{}', status: 500);
          return;
        }
        _jsonApi(request);
      });
      addTearDown(server.close);

      final client = DanmuApiSidecarClient(
        baseEndpoint: server.endpoint,
        searchRequestTimeout: const Duration(milliseconds: 300),
        searchDeadline: const Duration(seconds: 2),
        circuitFailureThreshold: 2,
        circuitCooldown: const Duration(seconds: 30),
      );
      addTearDown(client.dispose);

      expect(await client.searchAnime('Koori'), isEmpty);
      expect(await client.searchAnime('Koori'), isEmpty);
      expect(client.isServerCircuitOpen(server.endpoint), isTrue);
      expect(server.requestCount, 2);

      // The sidecar finishes booting; the health probe must clear the breaker.
      expect(await client.ensureSidecarAvailable(), isTrue);
      expect(client.isServerCircuitOpen(server.endpoint), isFalse);

      healthy = true;
      final results = await client.searchAnime('Koori');
      expect(results, hasLength(1));
      expect(results.single.serverUrl, server.endpoint);
    },
  );

  // Manual default-timeout measurement (15 s hard deadline). Kept out of the
  // normal suite so `flutter test` stays fast; run with:
  //   VELA_SIDECAR_TIMING=1 flutter test test/sidecar_search_deadline_test.dart
  test(
    'MANUAL default-timeout fan-out timings with 2 hanging + 1 fast server',
    () async {
      final hangA = await _startServer((request) {});
      final hangB = await _startServer((request) {});
      final fast = await _startServer((request) {
        if (request.uri.path.endsWith('/api/v2/search/anime')) {
          _json(request, '{"animes":[]}');
          return;
        }
        _json(request, '{}', status: 404);
      });
      addTearDown(() async {
        await hangA.close();
        await hangB.close();
        await fast.close();
      });

      final client = DanmuApiSidecarClient(
        baseEndpoint: hangA.endpoint,
        serverEndpoints: <DanmuServer>[
          (url: hangB.endpoint, label: 'hang-b'),
          (url: fast.endpoint, label: 'fast'),
        ],
      );
      addTearDown(client.dispose);

      final searchWatch = Stopwatch()..start();
      final results = await client.searchAnime('Koori');
      searchWatch.stop();
      // ignore: avoid_print
      print(
        'TIMING searchAnime elapsed=${searchWatch.elapsedMilliseconds}ms '
        'results=${results.length}',
      );

      final matchWatch = Stopwatch()..start();
      final match = await client.matchAndFetch(
        sourceId: 'danmu_api',
        fileName: 'Koori.mkv',
        fallbackTitle: 'Koori',
        fallbackEpisodeNumber: 2,
      );
      matchWatch.stop();
      // ignore: avoid_print
      print(
        'TIMING matchAndFetch elapsed=${matchWatch.elapsedMilliseconds}ms '
        'result=${match == null ? 'null' : match.episodeId}',
      );

      expect(results, isEmpty);
      expect(match, isNull);
    },
    skip: Platform.environment['VELA_SIDECAR_TIMING'] == '1'
        ? false
        : 'manual timing harness; set VELA_SIDECAR_TIMING=1',
    timeout: const Timeout(Duration(minutes: 3)),
  );
}

int _arrivalGapMs(_TestServer a, _TestServer b) {
  final first = a.firstRequestAt;
  final second = b.firstRequestAt;
  if (first == null || second == null) return 1 << 30;
  return (first.difference(second)).inMilliseconds.abs();
}

void _jsonApi(
  HttpRequest request, {
  String body = '{"animes":[{"bangumiId":"fast-1","animeTitle":"Koori"}]}',
}) {
  _json(request, body);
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
    testServer.record(request.uri);
    try {
      await handler(request);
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

  int get port => _server.port;

  String get endpoint => 'http://127.0.0.1:${_server.port}/87654321';

  int get requestCount => _requests.length;

  DateTime? get firstRequestAt =>
      _requestTimes.isEmpty ? null : _requestTimes.first;

  void record(Uri uri) {
    _requests.add(uri);
    _requestTimes.add(DateTime.now());
  }

  Future<void> close() => _server.close(force: true);
}
