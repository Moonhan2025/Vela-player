// Controlled deadline / fan-out / circuit-breaker coverage for
// DanmuApiSidecarClient. The fan-out tests use 127.0.0.1 HttpServers; the
// default-budget (15 s) test runs entirely on a virtual clock with an injected
// BaseClient stub, so no real socket and no real waiting is involved anywhere.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';

void main() {
  test('D01 D08 D13 cancelling manual search leaves shared TV match and episode 1 intact', () async {
    const title = '黑暗召唤师在地下恋爱中';
    final gate = Completer<http.Response>();
    var searches = 0;
    final client = DanmuApiSidecarClient(
      baseEndpoint: 'https://fixture.invalid',
      httpClient: MockClient((request) async {
        final path = request.url.path;
        if (path.contains('/search/')) {
          searches++;
          return gate.future;
        }
        if (path.contains('/bangumi/')) {
          final id = path.endsWith('/42') ? 101 : 999;
          return http.Response('{"bangumi":{"episodes":[{"episodeId":$id,"episodeNumber":1}]}}', 200);
        }
        return http.Response('[{"timestampMs":5,"text":"ok"}]', 200);
      }),
    );
    addTearDown(client.dispose);
    final automatic = client.matchAndFetch(sourceId: 'qa', fileName: '$title [01].mkv',
        fallbackTitle: title, fallbackEpisodeNumber: 1);
    await pumpEventQueue();
    final run = DanmuManualQuery();
    final manual = client.searchAnime(title, query: run);
    await pumpEventQueue();
    expect(searches, 1);
    run.cancel();
    expect(await manual, isEmpty);
    gate.complete(http.Response.bytes(utf8.encode('{"animes":['
        '{"animeId":41,"animeTitle":"$title 迷你剧场","episodeCount":12},'
        '{"animeId":42,"animeTitle":"$title","episodeCount":12}]}'), 200));
    final match = await automatic;
    expect(match?.episodeId, 101);
    expect(match?.comments.single.text, 'ok');
    expect(client.isServerCircuitOpen(client.baseEndpoint), isFalse);
  });

  test('D08 D11 automatic timeout cannot exhaust manual breaker, retry observes cooldown', () async {
    var calls = 0;
    var now = DateTime.utc(2026);
    final client = DanmuApiSidecarClient(
      baseEndpoint: 'https://fixture.invalid',
      circuitFailureThreshold: 1,
      clock: () => now,
      httpClient: MockClient((request) async {
        calls++;
        if (calls == 1) throw TimeoutException('private');
        if (calls == 2) return http.Response('', 500);
        return http.Response('{"animes":[]}', 200);
      }),
    );
    addTearDown(client.dispose);
    await client.searchAnime('auto');
    expect(client.isServerCircuitOpen(client.baseEndpoint), isTrue);
    Future<String?> manual() async {
      final query = DanmuManualQuery();
      await client.searchAnime('user', query: query);
      return query.notice(hasResults: false);
    }
    expect(await manual(), contains('30 秒'));
    now = now.add(const Duration(seconds: 8));
    expect(await manual(), contains('22 秒'));
    expect(calls, 2);
    now = now.add(const Duration(seconds: 23));
    expect(await manual(), isNull);
    expect(calls, 3);
  });

  test('D14 last cancelled observer aborts HTTP without waiting for the server', () async {
    final transport = _AbortObserver();
    final client = DanmuApiSidecarClient(
      baseEndpoint: 'https://fixture.invalid', httpClient: transport, circuitFailureThreshold: 1,
    );
    addTearDown(client.dispose);
    final query = DanmuManualQuery();
    final result = client.searchAnime('cancel', query: query);
    await transport.sent.future;
    query.cancel();
    await transport.aborted.future.timeout(const Duration(seconds: 1));
    expect(await result, isEmpty);
    expect(client.isServerCircuitOpen(client.baseEndpoint), isFalse);
  });

  test('lifecycle observes a shared probe and an externally owned endpoint', () async {
    final response = Completer<http.Response>();
    var requests = 0;
    final client = DanmuApiSidecarClient(
      baseEndpoint: 'http://sidecar.test',
      httpClient: MockClient((_) {
        requests++;
        return response.future;
      }),
    );
    addTearDown(client.dispose);

    final SidecarLifecycle lifecycle = client;
    expect(lifecycle.state, SidecarLifecycleState.idle);
    final first = lifecycle.ensureSidecarAvailable();
    final second = lifecycle.ensureSidecarAvailable();
    expect(lifecycle.state, SidecarLifecycleState.starting);
    response.complete(http.Response('[]', 200));
    expect(await Future.wait([first, second]), [true, true]);
    expect(requests, 1);
    expect(lifecycle.state, SidecarLifecycleState.external);
    expect(lifecycle.lastError, isEmpty);
    expect(lifecycle.sidecarLogPath, isEmpty);

    client.dispose();
    expect(lifecycle.state, SidecarLifecycleState.stopped);
  });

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
          '{"episodeId":77,"animeTitle":"Koori","episodeTitle":"第2话","matchType":"hash"}]}',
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
      fileHash16Mb: '0123456789abcdef0123456789abcdef',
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

  // Deterministic default-budget (15 s) coverage.
  //
  // No real socket, no `VELA_SIDECAR_TIMING` opt-in and no `fake_async`
  // dependency: a `ZoneSpecification` intercepts every `Timer`/periodic timer
  // created inside the zone, so the client's own `.timeout(...)` calls are
  // driven by a virtual clock. The injected `http.BaseClient` stub answers two
  // endpoints not at all and one instantly, exactly like the wedged-proxy
  // scenario the deadline exists for. Wall-clock cost is asserted below 100 ms.
  test(
    'default 15s search/match deadlines settle deterministically under a virtual clock',
    () async {
      final clock = _VirtualClock();
      final wall = Stopwatch()..start();
      var fastBatches = 0;
      var firstBatchAt = Duration.zero;
      var searchSettledAt = Duration.zero;
      var matchSettledAt = Duration.zero;
      var searchSettled = false;
      var matchSettled = false;

      await runZoned(
        () async {
          final stub = _DeterministicSidecarClient();
          final client = DanmuApiSidecarClient(
            baseEndpoint: '$_hangHostA:9321',
            serverEndpoints: <DanmuServer>[
              (url: '$_hangHostB:9321', label: 'hang-b'),
              (url: '$_fastHost:9321', label: 'fast'),
            ],
            httpClient: stub,
            clock: () => clock.now,
          );
          addTearDown(client.dispose);
          addTearDown(stub.close);

          final searchFuture = client.searchAnime(
            'Koori',
            onPartialResults: (batch) {
              fastBatches++;
              if (fastBatches == 1) {
                firstBatchAt = clock.now.difference(clock.startedAt);
              }
            },
          );
          unawaited(
            searchFuture.then((_) {
              searchSettled = true;
              searchSettledAt = clock.now.difference(clock.startedAt);
            }),
          );

          // The fast endpoint must surface through onPartialResults at t=0,
          // long before the aggregate future is allowed to settle.
          await _flushMicrotasks();
          expect(fastBatches, 1, reason: 'fast endpoint must stream at t=0');
          expect(firstBatchAt, Duration.zero);
          expect(searchSettled, isFalse);

          await clock.elapse(const Duration(milliseconds: 14999));
          expect(
            searchSettled,
            isFalse,
            reason: '14.999s is still inside the 15s searchDeadline',
          );

          await clock.elapse(const Duration(milliseconds: 1));
          await _flushMicrotasks();
          expect(searchSettled, isTrue, reason: '15s must unblock the fan-out');
          expect(searchSettledAt, const Duration(milliseconds: 15000));
          final results = await searchFuture;
          expect(results, hasLength(1));
          expect(results.single.bangumiId, 'fast-1');

          // The match flow reuses the same wedged endpoints. Discovery resolves
          // from the fast endpoint instantly, then the winning comment fetch is
          // held to the very end of the same 15s hard deadline.
          final matchStartedAt = clock.now;
          final matchFuture = client.matchAndFetch(
            sourceId: 'danmu_api',
            fileName: 'Koori.mkv',
            fallbackTitle: 'Koori',
            fallbackEpisodeNumber: 2,
          );
          unawaited(
            matchFuture.then((_) {
              matchSettled = true;
              matchSettledAt = clock.now.difference(matchStartedAt);
            }),
          );

          await clock.elapse(const Duration(milliseconds: 14999));
          expect(
            matchSettled,
            isFalse,
            reason: '14.999s is still inside the 15s matchDeadline',
          );

          await clock.elapse(const Duration(milliseconds: 1));
          await _flushMicrotasks();
          expect(matchSettled, isTrue);
          expect(matchSettledAt, const Duration(milliseconds: 15000));
          expect(await matchFuture, isNull);

          // Nothing may leak: every budget timer is either fired or cancelled.
          expect(clock.activeTimerCount, 0);
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, onFire) =>
              clock.createTimer(duration, onFire),
          createPeriodicTimer: (self, parent, zone, period, onFire) =>
              clock.createPeriodicTimer(period, onFire),
        ),
      );

      wall.stop();
      expect(
        wall.elapsedMilliseconds,
        lessThan(100),
        reason: 'virtual clock must not burn real wall time',
      );
    },
  );
}

const String _hangHostA = 'http://hang-a.invalid';
const String _hangHostB = 'http://hang-b.invalid';
const String _fastHost = 'http://fast.invalid';

/// Pumps pending microtasks without creating a real (or virtual) timer.
Future<void> _flushMicrotasks() async {
  for (var i = 0; i < 32; i++) {
    await Future<void>.microtask(() {});
  }
}

class _AbortObserver extends http.BaseClient {
  final sent = Completer<void>();
  final aborted = Completer<void>();
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    sent.complete();
    await (request as http.Abortable).abortTrigger!;
    aborted.complete();
    throw http.RequestAbortedException();
  }
}

class _VirtualTimer implements Timer {
  _VirtualTimer(
    this._clock,
    this.dueAt,
    this._onFire, {
    this.period,
  });

  final _VirtualClock _clock;
  final void Function() _onFire;
  final Duration? period;
  DateTime dueAt;
  bool _active = true;
  int _tick = 0;

  @override
  bool get isActive => _active;

  @override
  int get tick => _tick;

  @override
  void cancel() {
    if (!_active) return;
    _active = false;
    _clock._timers.remove(this);
  }

  void fire() {
    if (!_active) return;
    _tick++;
    final period = this.period;
    if (period != null) {
      dueAt = dueAt.add(period);
    } else {
      _active = false;
      _clock._timers.remove(this);
    }
    _onFire();
  }
}

/// Minimal virtual wall clock that owns every timer created inside the zone.
class _VirtualClock {
  _VirtualClock()
      : now = DateTime.utc(2026, 1, 1, 12),
        startedAt = DateTime.utc(2026, 1, 1, 12);

  DateTime now;
  final DateTime startedAt;
  final List<_VirtualTimer> _timers = <_VirtualTimer>[];

  int get activeTimerCount => _timers.where((t) => t.isActive).length;

  Timer createTimer(Duration duration, void Function() onFire) {
    final timer = _VirtualTimer(this, now.add(duration), onFire);
    _timers.add(timer);
    return timer;
  }

  Timer createPeriodicTimer(Duration period, void Function(Timer) onFire) {
    late final _VirtualTimer timer;
    timer = _VirtualTimer(
      this,
      now.add(period),
      () => onFire(timer),
      period: period,
    );
    _timers.add(timer);
    return timer;
  }

  /// Advances virtual time, firing every due timer in due order and letting the
  /// resulting async continuations settle before the next one.
  Future<void> elapse(Duration delta) async {
    final target = now.add(delta);
    while (true) {
      await _flushMicrotasks();
      _VirtualTimer? next;
      for (final timer in _timers) {
        if (!timer.isActive || timer.dueAt.isAfter(target)) continue;
        if (next == null || timer.dueAt.isBefore(next.dueAt)) {
          next = timer;
        }
      }
      if (next == null) break;
      now = next.dueAt;
      next.fire();
    }
    now = target;
    await _flushMicrotasks();
  }
}

/// `http.BaseClient` stub: two endpoints never answer, one answers discovery
/// instantly but deliberately holds its comment endpoint so the 15s match
/// deadline is exercised end to end.
class _DeterministicSidecarClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final host = request.url.host;
    if (host == 'hang-a.invalid' || host == 'hang-b.invalid') {
      return Completer<http.StreamedResponse>().future;
    }
    final path = request.url.path;
    if (path.endsWith('/api/v2/search/anime')) {
      return Future<http.StreamedResponse>.value(
        _streamed(request, <String, Object?>{
          'animes': <Object?>[
            <String, Object?>{
              'bangumiId': 'fast-1',
              'animeTitle': 'Koori',
              'episodeCount': 12,
            },
          ],
        }),
      );
    }
    if (path.startsWith('/api/v2/bangumi/')) {
      return Future<http.StreamedResponse>.value(
        _streamed(request, <String, Object?>{
          'bangumi': <String, Object?>{
            'episodes': <Object?>[
              <String, Object?>{
                'episodeId': 1001,
                'episodeNumber': '1',
                'episodeTitle': '第1话',
              },
              <String, Object?>{
                'episodeId': 1002,
                'episodeNumber': '2',
                'episodeTitle': '第2话',
              },
            ],
          },
        }),
      );
    }
    if (path.startsWith('/api/v2/comment/')) {
      return Completer<http.StreamedResponse>().future;
    }
    return Future<http.StreamedResponse>.value(
      _streamed(request, const <String, Object?>{}, status: 404),
    );
  }

  static http.StreamedResponse _streamed(
    http.BaseRequest request,
    Object? json, {
    int status = 200,
  }) {
    final bytes = utf8.encode(jsonEncode(json));
    return http.StreamedResponse(
      Stream<List<int>>.value(bytes),
      status,
      contentLength: bytes.length,
      request: request,
      headers: const <String, String>{
        'content-type': 'application/json; charset=utf-8',
      },
    );
  }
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
