import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_media_lease.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/stream_source_health_store.dart';

import 'stream_play_request_test.dart' hide main;

void main() {
  test('late checkpoint load keeps fresh samples and rejects malformed history', () {
    final clock = DateTime.utc(2026);
    final original = StreamSourceHealthStore(clock: () => clock);
    for (final id in ['slow', 'fresh']) {
      for (var i = 0; i < 12; i++) {
        original.record(id, succeeded: false, elapsedMs: i);
      }
    }
    final loaded = StreamSourceHealthStore(clock: () => clock);
    loaded.record('fresh', succeeded: true, elapsedMs: 32);
    loaded.restore({
      ...original.checkpoint(),
      'bad': {
        'samples': [
          [true, -1],
        ],
      },
    });
    expect(loaded.read('fresh').successes, 1);
    expect(loaded.read('slow').consecutiveFailures, 12);
    expect(loaded.read('slow').cooldownUntil, clock.add(const Duration(minutes: 2)));
    expect(loaded.read('bad').attempts, 0);
  });
  test('only the latest ten contribute to rates and median', () {
    final store = StreamSourceHealthStore();
    for (var i = 0; i <= 10; i++) {
      store.record('a', succeeded: i > 1, elapsedMs: i * 100);
    }
    final s = store.read('a');
    expect(s.attempts, 10);
    expect(s.successRate, 0.9);
    expect(s.medianMs, 550);
    expect(s.consecutiveFailures, 0);
  });
  test('stable ties, speed, consecutive failures, cooldown deadline and recovery', () {
    var now = DateTime.utc(2026);
    final store = StreamSourceHealthStore(clock: () => now);
    for (final ms in [300, 9000]) {
      store.record('$ms', succeeded: true, elapsedMs: ms);
    }
    for (var i = 0; i < 3; i++) {
      store.record('dead', succeeded: false, elapsedMs: 1);
    }
    expect(store.read('dead').consecutiveFailures, 3);
    final end = store.read('dead').cooldownUntil!;
    expect(store.rank(['z', '9000', 'a', 'dead', '300'], (s) => s), ['300', 'z', 'a', '9000', 'dead']);
    now = end;
    expect(store.read('dead').cooldownUntil, isNull);
    store.record('dead', succeeded: false, elapsedMs: 1);
    expect(store.read('dead').cooldownUntil, isNotNull);
    store.record('dead', succeeded: true, elapsedMs: 1);
    expect(store.read('dead').cooldownUntil, isNull);
    expect(store.read('dead').consecutiveFailures, 0);
  });

  test('failed external output releases the lease before next rule opens', () async {
    final first = fixtureCompile(fixtureRulePayload(name: 'First Rule', prefix: '/r1'));
    final second = fixtureCompile(fixtureRulePayload(name: 'Second Rule', prefix: '/r2'));
    final client = FakeRuleHttpClient((request) async {
      final round = request.uri.path.startsWith('/r2') ? '/r2' : '/r1';
      if (request.uri.path == '$round/search') {
        return fixtureOk(fixtureSearchBody('Target Work 第二季', '$round/work/1'));
      }
      if (request.uri.path == '$round/work/1') {
        return fixtureOk(fixtureChapterBody(firstHref: '$round/play/1'));
      }
      return fixtureOk('<video src="/media/ok.m3u8"></video>');
    });
    final leases = FakeLeaseFactory();
    final events = <String>[];
    final handoffs = <StreamPlayOpenHandoff>[];
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[first, second],
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: client,
        leaseFactory: leases.open,
        open: (handoff) async {
          final call = events.length;
          events.add('open-$call');
          handoffs.add(handoff);
          if (call == 0) return false;
          return true;
        },
      ),
    );

    expect(result.outcome, StreamOpenOutcome.opened);
    expect(result.openedSource!.key, handoffs[1].source.key);
    expect(result.openedSource!.endpointId, 'stream-rule:${second.document.id}');
    expect(events, <String>['open-0', 'open-1']);
    expect(leases.issued, 2);
    expect(leases.releaseCalls, 1);
  });

  test('cancellation during external open reclaims lease and transfers nothing', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'Cancel Rule'));
    final client = FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/search') {
        return fixtureOk(fixtureSearchBody('Target Work 第二季', '/r1/work/1'));
      }
      if (request.uri.path == '/r1/work/1') {
        return fixtureOk(fixtureChapterBody());
      }
      return fixtureOk('<video src="/media/cancel.m3u8"></video>');
    });
    final leases = FakeLeaseFactory();
    final lifecycle = StreamOpenLifecycle();
    final started = Completer<StreamPlayOpenHandoff>();
    final gate = Completer<bool>();
    final resultFuture = openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: lifecycle,
        rules: <CompiledStreamRule>[rule],
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: client,
        leaseFactory: leases.open,
        open: (handoff) {
          if (!started.isCompleted) started.complete(handoff);
          return gate.future;
        },
      ),
    );
    await started.future;
    lifecycle.cancel();
    await Future<void>.delayed(Duration.zero);
    expect(leases.releaseCalls, 1);
    gate.complete(true);
    final result = await resultFuture;
    expect(result.outcome, StreamOpenOutcome.cancelled);
    expect(result.openedSource, isNull);
    expect(leases.releaseCalls, 1);
  });

  test('manual selection supersedes automatic and opens only manual rule', () async {
    final auto = fixtureCompile(fixtureRulePayload(name: 'Auto Rule', prefix: '/r1'));
    final manual = fixtureCompile(fixtureRulePayload(name: 'Manual Rule', prefix: '/r2'));
    final client = FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/search') {
        return fixtureOk(fixtureSearchBody('Target Work 第二季', '/r1/work/1'));
      }
      if (request.uri.path == '/r2/search') {
        return fixtureOk(fixtureSearchBody('Target Work 第二季', '/r2/work/1'));
      }
      if (request.uri.path == '/r1/work/1') {
        return fixtureOk(fixtureChapterBody(firstHref: '/r1/play/1'));
      }
      if (request.uri.path == '/r2/work/1') {
        return fixtureOk(fixtureChapterBody(firstHref: '/r2/play/1'));
      }
      return fixtureOk('<video src="/media/manual.m3u8"></video>');
    });
    final lifecycle = StreamOpenLifecycle();
    final leases = FakeLeaseFactory();
    final autoOpenStarted = Completer<void>();
    final autoGate = Completer<bool>();
    final openedRules = <String>[];
    final autoFuture = openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: lifecycle,
        rules: <CompiledStreamRule>[auto],
        work: fixtureWork(),
        episode: fixtureEpisode,
        automatic: true,
        httpClient: client,
        leaseFactory: leases.open,
        open: (handoff) async {
          openedRules.add(handoff.source.endpointId);
          if (!autoOpenStarted.isCompleted) autoOpenStarted.complete();
          return autoGate.future;
        },
      ),
    );
    await autoOpenStarted.future;
    final manualFuture = openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: lifecycle,
        rules: <CompiledStreamRule>[auto, manual],
        work: fixtureWork(),
        episode: fixtureEpisode,
        manualRuleId: manual.document.id,
        httpClient: client,
        leaseFactory: leases.open,
        open: (handoff) async {
          openedRules.add(handoff.source.endpointId);
          return true;
        },
      ),
    );
    final autoResult = await autoFuture;
    expect(autoResult.outcome, StreamOpenOutcome.superseded);
    final manualResult = await manualFuture;
    expect(manualResult.outcome, StreamOpenOutcome.opened);
    expect(manualResult.openedSource!.endpointId, 'stream-rule:${manual.document.id}');
    expect(manualResult.openedSource!.providerItemId, startsWith('stream:'));
    autoGate.complete(true);
    await Future<void>.delayed(Duration.zero);
    expect(openedRules, <String>['stream-rule:${auto.document.id}', 'stream-rule:${manual.document.id}']);
    expect(leases.releaseCalls, 1);
  });

  test('unapproved host is rejected; public http rule source still works', () async {
    final unapprovedRule = fixtureCompile(fixtureRulePayload(name: 'Unapproved Rule'));
    final client = FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/search') {
        return fixtureOk(fixtureSearchBody('Target Work 第二季', 'https://evil.example.test/work/1'));
      }
      return fixtureOk(fixtureChapterBody());
    });
    final leases = FakeLeaseFactory();
    var openCalls = 0;
    final unapproved = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[unapprovedRule],
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: client,
        leaseFactory: leases.open,
        open: (handoff) async {
          openCalls += 1;
          return true;
        },
      ),
    );
    expect(unapproved.outcome, StreamOpenOutcome.failed);
    expect(client.requests, hasLength(1));
    expect(client.requests.single.stage, StreamRuleStageKind.search);
    expect(leases.issued, 0);
    expect(openCalls, 0);

    final httpRule = fixtureCompile(fixtureRulePayload(name: 'Public HTTP Rule', baseUrl: 'http://alpha.example.test'));
    final httpClient = FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/search') {
        return fixtureOk(fixtureSearchBody('Target Work 第二季', '/r1/work/1'));
      }
      if (request.uri.path == '/r1/work/1') {
        return fixtureOk(fixtureChapterBody());
      }
      return fixtureOk('<video src="/media/http.m3u8"></video>');
    });
    final httpResult = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[httpRule],
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: httpClient,
        leaseFactory: leases.open,
        open: (handoff) async => true,
      ),
    );
    expect(httpResult.outcome, StreamOpenOutcome.opened);
    expect(httpClient.requests, isNotEmpty);
    expect(httpClient.requests.every((request) => request.uri.scheme == 'http'), isTrue);
  });

  test('negative: rule A redirect to rule B host is rejected', () async {
    final ruleA = fixtureCompile(fixtureRulePayload(name: 'Rule A', prefix: '/a', baseUrl: 'https://a.example.test'));
    final ruleB = fixtureCompile(fixtureRulePayload(name: 'Rule B', prefix: '/b', baseUrl: 'https://b.example.test'));
    final client = FakeRuleHttpClient((request) async {
      if (request.uri.host == 'a.example.test') {
        if (request.uri.path == '/a/search') {
          return fixtureOk(
            fixtureSearchBody('Target Work 第二季', '/a/work/1'),
            finalUri: 'https://b.example.test/landing',
          );
        }
        if (request.uri.path == '/a/work/1') {
          return fixtureOk(fixtureChapterBody(firstHref: '/a/play/1'));
        }
        return fixtureOk('<video src="/media/3.m3u8"></video>');
      }
      if (request.uri.path == '/b/search') {
        return fixtureOk(fixtureSearchBody('Wrong Work', '/b/work/1'));
      }
      return fixtureOk('<root></root>');
    });
    var openCalls = 0;
    final leases = FakeLeaseFactory();
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[ruleA, ruleB],
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: client,
        leaseFactory: leases.open,
        open: (handoff) async {
          openCalls += 1;
          return true;
        },
      ),
    );
    expect(result.outcome, StreamOpenOutcome.failed);
    expect(openCalls, 0);
    expect(leases.issued, 0);
    expect(client.requests.where((request) => request.uri.host == 'a.example.test'), hasLength(1));
  });

  test('negative: payload self-reported CDN domain is not trusted', () async {
    final rule = fixtureCompile(
      fixtureRulePayload(
        name: 'Self CDN Rule',
        extra: <String, Object?>{
          'cdnHosts': 'https://cdn.evil.example.test/media',
          'approvedDomains': <Object?>['https://cdn.evil.example.test'],
        },
      ),
    );
    final client = FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/search') {
        return fixtureOk(fixtureSearchBody('Target Work 第二季', '/r1/work/1'));
      }
      if (request.uri.path == '/r1/work/1') {
        return fixtureOk(fixtureChapterBody());
      }
      return fixtureOk('<video src="https://127.0.0.1/media/3.m3u8"></video>');
    });
    var openCalls = 0;
    final leases = FakeLeaseFactory();
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: client,
        leaseFactory: leases.open,
        open: (handoff) async {
          openCalls += 1;
          return true;
        },
      ),
    );
    expect(result.outcome, StreamOpenOutcome.failed);
    expect(openCalls, 0);
    expect(leases.issued, 0);
  });

  test('manualWorkKeyword and manualWorkIndex lock specific search item directly', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'Direct Lock Rule'));
    final requestedUris = <Uri>[];
    final client = FakeRuleHttpClient((request) async {
      requestedUris.add(request.uri);
      if (request.uri.path == '/r1/search') {
        return fixtureOk(
          "<root><li class='hit'><span class='name'>Unrelated Title A</span>"
          '<a href="/r1/work/a">x</a></li>'
          "<li class='hit'><span class='name'>Custom Alias Entry B</span>"
          '<a href="/r1/work/b">x</a></li></root>',
        );
      }
      if (request.uri.path == '/r1/work/b') {
        return fixtureOk(fixtureChapterBody(firstHref: '/r1/play/b1'));
      }
      return fixtureOk('<video src="/media/direct-lock.m3u8"></video>');
    });
    final leases = FakeLeaseFactory();
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: fixtureWork(),
        episode: fixtureEpisode,
        manualRuleId: rule.document.id,
        manualWorkKeyword: 'Direct Keyword',
        manualWorkIndex: 1,
        httpClient: client,
        leaseFactory: leases.open,
        open: (_) async => true,
      ),
    );
    expect(result.outcome, StreamOpenOutcome.opened);
    expect(
      requestedUris.any((uri) => uri.path == '/r1/search' && uri.queryParameters['q'] == 'Direct Keyword'),
      isTrue,
    );
    expect(requestedUris.any((uri) => uri.path == '/r1/work/b'), isTrue);
    expect(requestedUris.any((uri) => (uri.queryParameters['q'] ?? '').contains('Target')), isFalse);
  });

  test('automatically falls back to second qualifying road when first road lease returns 403', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'Multi Road Fallback Rule'));
    final requestedPaths = <String>[];
    final client = FakeRuleHttpClient((request) async {
      requestedPaths.add(request.uri.path);
      if (request.uri.path == '/r1/search') {
        return fixtureOk(fixtureSearchBody('Target Work 第二季', '/r1/work/1'));
      }
      if (request.uri.path == '/r1/work/1') {
        return fixtureOk(fixtureChapterBody(firstHref: '/r1/play/road1', secondHref: '/r1/play/road2'));
      }
      if (request.uri.path == '/r1/play/road1') {
        return fixtureOk('<video src="/media/road1-blocked.m3u8"></video>');
      }
      return fixtureOk('<video src="/media/road2-ok.m3u8"></video>');
    });
    final leases = FakeLeaseFactory();
    final leaseGrants = <StreamMediaLeaseGrant>[];
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: client,
        leaseFactory: (grant, {required transport, required addressPolicy, required cancellation}) async {
          leaseGrants.add(grant);
          if (grant.mediaUri.path.contains('road1-blocked')) {
            throw const StreamMediaLeaseException(StreamMediaLeaseError.upstreamFailed);
          }
          return leases.open(grant, transport: transport, addressPolicy: addressPolicy, cancellation: cancellation);
        },
        open: (_) async => true,
      ),
    );
    expect(result.outcome, StreamOpenOutcome.opened);
    expect(leaseGrants, hasLength(2));
    expect(leaseGrants[0].mediaUri.path, '/media/road1-blocked.m3u8');
    expect(leaseGrants[1].mediaUri.path, '/media/road2-ok.m3u8');
    expect(requestedPaths, contains('/r1/play/road1'));
    expect(requestedPaths, contains('/r1/play/road2'));
  });

  test('explicit manualRoadIndex does not fall back to other roads on 403', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'Manual Road No Fallback'));
    final requestedPaths = <String>[];
    final client = FakeRuleHttpClient((request) async {
      requestedPaths.add(request.uri.path);
      if (request.uri.path == '/r1/search') {
        return fixtureOk(fixtureSearchBody('Target Work 第二季', '/r1/work/1'));
      }
      if (request.uri.path == '/r1/work/1') {
        return fixtureOk(fixtureChapterBody(firstHref: '/r1/play/road1', secondHref: '/r1/play/road2'));
      }
      if (request.uri.path == '/r1/play/road1') {
        return fixtureOk('<video src="/media/road1-blocked.m3u8"></video>');
      }
      return fixtureOk('<video src="/media/road2-ok.m3u8"></video>');
    });
    final leaseGrants = <StreamMediaLeaseGrant>[];
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: fixtureWork(),
        episode: fixtureEpisode,
        manualRoadIndex: 0,
        httpClient: client,
        leaseFactory: (grant, {required transport, required addressPolicy, required cancellation}) async {
          leaseGrants.add(grant);
          throw const StreamMediaLeaseException(StreamMediaLeaseError.upstreamFailed);
        },
        open: (_) async => true,
      ),
    );
    expect(result.outcome, StreamOpenOutcome.failed);
    expect(leaseGrants, hasLength(1));
    expect(leaseGrants.single.mediaUri.path, '/media/road1-blocked.m3u8');
    expect(requestedPaths, contains('/r1/play/road1'));
    expect(requestedPaths, isNot(contains('/r1/play/road2')));
  });

  test('caps single-source multi-road fallback to at most 2 fallback roads (3 attempts total)', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'Capped Multi Road Fallback'));
    final requestedPaths = <String>[];
    final client = FakeRuleHttpClient((request) async {
      requestedPaths.add(request.uri.path);
      if (request.uri.path == '/r1/search') {
        return fixtureOk(fixtureSearchBody('Target Work 第二季', '/r1/work/1'));
      }
      if (request.uri.path == '/r1/work/1') {
        return fixtureOk(
          '<root>'
          '<div class="road" data-road="线路一"><a href="/r1/play/r1">第二季 第1集</a></div>'
          '<div class="road" data-road="线路二"><a href="/r1/play/r2">第二季 第1集</a></div>'
          '<div class="road" data-road="线路三"><a href="/r1/play/r3">第二季 第1集</a></div>'
          '<div class="road" data-road="线路四"><a href="/r1/play/r4">第二季 第1集</a></div>'
          '</root>',
        );
      }
      return fixtureOk('<video src="/media${request.uri.path}.m3u8"></video>');
    });
    final leaseGrants = <StreamMediaLeaseGrant>[];
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: client,
        leaseFactory: (grant, {required transport, required addressPolicy, required cancellation}) async {
          leaseGrants.add(grant);
          throw const StreamMediaLeaseException(StreamMediaLeaseError.upstreamFailed);
        },
        open: (_) async => true,
      ),
    );
    expect(result.outcome, StreamOpenOutcome.failed);
    expect(leaseGrants, hasLength(3));
    expect(requestedPaths, contains('/r1/play/r1'));
    expect(requestedPaths, contains('/r1/play/r2'));
    expect(requestedPaths, contains('/r1/play/r3'));
    expect(requestedPaths, isNot(contains('/r1/play/r4')));
  });

  test('manualWorkItem skips search requests and reuses preloaded chapters across road fallback', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'Preloaded Work Reuse Rule'));
    final requestedPaths = <String>[];
    final client = FakeRuleHttpClient((request) async {
      requestedPaths.add(request.uri.path);
      if (request.uri.path == '/r1/work/preloaded') {
        return fixtureOk(fixtureChapterBody(firstHref: '/r1/play/road1', secondHref: '/r1/play/road2'));
      }
      if (request.uri.path == '/r1/play/road1') {
        return fixtureOk('<video src="/media/road1-403.m3u8"></video>');
      }
      if (request.uri.path == '/r1/play/road2') {
        return fixtureOk('<video src="/media/road2-ok.m3u8"></video>');
      }
      return fixtureOk('<html>unexpected</html>');
    });
    final leases = FakeLeaseFactory();
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: fixtureWork(),
        episode: fixtureEpisode,
        manualRuleId: rule.document.id,
        manualWorkKeyword: 'Target Work',
        manualWorkIndex: 0,
        manualWorkItem: StreamRuleSearchItem(
          name: 'Target Work 第二季',
          url: Uri.parse('https://alpha.example.test/r1/work/preloaded'),
          source: '/r1/work/preloaded',
        ),
        httpClient: client,
        leaseFactory: (grant, {required transport, required addressPolicy, required cancellation}) async {
          if (grant.mediaUri.path.contains('road1-403')) {
            throw const StreamMediaLeaseException(StreamMediaLeaseError.upstreamFailed, detailCode: 'http:403');
          }
          return leases.open(grant, transport: transport, addressPolicy: addressPolicy, cancellation: cancellation);
        },
        open: (_) async => true,
      ),
    );
    expect(result.outcome, StreamOpenOutcome.opened);
    expect(requestedPaths.where((path) => path == '/r1/search'), isEmpty);
    expect(requestedPaths.where((path) => path == '/r1/work/preloaded'), hasLength(1));
    expect(requestedPaths, contains('/r1/play/road1'));
    expect(requestedPaths, contains('/r1/play/road2'));
  });

  test('locked work confirms season for unseasoned title and rejects conflicting season title', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'Alpha'));
    final client = FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/work/unseasoned' || request.uri.path == '/r1/work/s1-conflict') {
        return fixtureOk('<div class="road"><a href="/r1/play/ep1">第01集</a></div>');
      }
      if (request.uri.path == '/r1/play/ep1') {
        return fixtureOk('<video src="/media/ep1.m3u8"></video>');
      }
      return fixtureOk('<html>unexpected</html>');
    });

    final leases = FakeLeaseFactory();
    final okResult = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: fixtureWork(season: 2, episode: 1),
        episode: fixtureEpisode,
        manualRuleId: rule.document.id,
        manualWorkKeyword: 'Target Work',
        manualWorkIndex: 0,
        manualWorkItem: StreamRuleSearchItem(
          name: 'Target Work',
          url: Uri.parse('https://alpha.example.test/r1/work/unseasoned'),
          source: '/r1/work/unseasoned',
        ),
        httpClient: client,
        leaseFactory: leases.open,
        open: (_) async => true,
      ),
    );
    expect(okResult.outcome, StreamOpenOutcome.opened);

    final conflictResult = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: fixtureWork(season: 2, episode: 1),
        episode: fixtureEpisode,
        manualRuleId: rule.document.id,
        manualWorkKeyword: 'Target Work',
        manualWorkIndex: 0,
        manualWorkItem: StreamRuleSearchItem(
          name: 'Target Work 第一季',
          url: Uri.parse('https://alpha.example.test/r1/work/s1-conflict'),
          source: '/r1/work/s1-conflict',
        ),
        httpClient: client,
        leaseFactory: leases.open,
        open: (_) async => true,
      ),
    );
    expect(conflictResult.outcome, StreamOpenOutcome.failed);
    expect(conflictResult.businessFailures, contains(StreamOpenBusinessFailure.wrongSeason));
  });
}
