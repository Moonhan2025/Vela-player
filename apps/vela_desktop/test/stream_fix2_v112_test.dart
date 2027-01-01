import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/app/stream_directory_discovery.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/app/stream_play/probe_coordinator.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_range_lease.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_catalog_cache.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_source_health_store.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/webview_media_sniffer.dart';

import 'stream_f1_v112_test.dart' show respond, source;
import 'stream_play_request_test.dart' hide main;
import 'stream_startup_speedup_s1_test.dart' show Sniffer;

class _Capture extends Sniffer {
  final pages = <WebViewPageRequest>[];
  @override
  Future<WebViewPageResult> capturePage(WebViewPageRequest request) async {
    pages.add(request);
    final body = request.url.path.endsWith('/search')
        ? fixtureSearchBody('Target Work S2', '/work')
        : fixturePlainSeasonChapterBody();
    return WebViewPageResult.page(html: body, text: body, statusCode: 200, finalUrl: request.url);
  }
}

void main() {
  test('Helium fastStart leaves channel headroom on small budgets', () {
    for (final ms in [800, 2500, 2999]) {
      final args = WebViewSniffRequest(
        sessionId: 'short',
        url: Uri.parse('https://example.invalid'),
        timeoutMs: ms,
        verificationTimeoutMs: ms,
        fastStart: true,
      ).toChannelArguments();
      expect(args['initialTimeoutMs'] as int, inInclusiveRange(10, ms - 100));
      expect(args['timeoutMs'], ms);
    }
  });
  test('directory search and chapter capture inherit adBlocker=false', () async {
    final browser = _Capture();
    final rule = fixtureCompile(
      fixtureRulePayload(
        name: 'capture',
        baseUrl: 'https://capture.example.invalid',
        extra: {'adBlocker': false},
      ),
    );
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        rules: [rule],
        lifecycle: StreamOpenLifecycle(),
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: FakeRuleHttpClient(
          (r) => r.stage == StreamRuleStageKind.play
              ? respond(r)
              : const StreamRuleHttpResult.failure(StreamFetchStatus.httpError, statusCode: 403),
        ),
        webViewSniffer: browser,
        leaseFactory: FakeLeaseFactory().open,
        open: (h) async {
          await h.release();
          return true;
        },
      ),
    );
    expect(result.opened, isTrue);
    expect(browser.pages.map((p) => p.toChannelArguments()['adBlocker']), [false, false]);
  });
  testWidgets('single native sniff is cancelled at resolve deadline before total timeout', (tester) async {
    final browser = Sniffer();
    final rule = source('single', web: true);
    final future = openStreamPlayRequest(
      StreamPlayRequest(
        rules: [rule],
        lifecycle: StreamOpenLifecycle(),
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: FakeRuleHttpClient(
          (r) => r.stage == StreamRuleStageKind.play ? fixtureOk('<html/>') : respond(r),
        ),
        webViewSniffer: browser,
        leaseFactory: FakeLeaseFactory().open,
        open: (h) async => false,
      ),
    );
    await tester.pump();
    expect(browser.started, hasLength(1));
    await tester.pump(const Duration(seconds: 10));
    expect(browser.cancelled, [browser.started.single]);
    final result = await future;
    expect(result.opened, isFalse);
    expect(result.shardFailures, contains(StreamOpenShardFailure.resolveTimeout));
  });
  testWidgets('lease rejection outranks another resolver timeout', (tester) async {
    final browser = Sniffer();
    final future = openStreamPlayRequest(
      StreamPlayRequest(
        rules: [source('lease', api: true), source('slow', web: true)],
        lifecycle: StreamOpenLifecycle(),
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: FakeRuleHttpClient(
          (r) => r.uri.host.startsWith('slow') && r.stage == StreamRuleStageKind.play
              ? fixtureOk('<html/>')
              : respond(r),
        ),
        webViewSniffer: browser,
        leaseFactory: (grant, {required transport, required addressPolicy, required cancellation}) async {
          throw const StreamRangeLeaseException(StreamRangeLeaseError.upstreamRejected);
        },
        open: (h) async => false,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 12));
    final result = await future;
    expect(result.shardFailures, contains(StreamOpenShardFailure.resolveTimeout));
    expect(result.failureHint, contains('403'));
    expect(StreamSessionBinding.failureMessage(result), contains('403'));
  });

  test('four prepared sources cannot exceed three actual opens', () async {
    final leases = FakeLeaseFactory();
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        rules: [for (var i = 0; i < 4; i++) source('race$i', api: true)],
        lifecycle: StreamOpenLifecycle(),
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: FakeRuleHttpClient(respond),
        healthStore: StreamSourceHealthStore(),
        leaseFactory: leases.open,
        open: (h) async => false,
      ),
    );
    expect(result.opened, isFalse);
    expect(result.stats.openAttempts, 3);
    expect(result.stats.startedProbes, 4);
    expect(result.stats.unattemptedCandidates, 0);
    expect(leases.releaseCalls, leases.issued);
  });
  test('deepest failure survives a rejected directory among 19 sources', () {
    String message(StreamOpenShardFailure failure, [String? hint]) => StreamSessionBinding.failureMessage(
      StreamOpenResult(
        failureHint: hint,
        outcome: StreamOpenOutcome.failed,
        stats: const StreamOpenStats(
          configuredCandidates: 19,
          selectableCandidates: 19,
          queriedCandidates: 19,
          qualifiedCandidates: 1,
          qualifiedAttempts: 1,
          openAttempts: 1,
          authRefreshes: 0,
          businessFailures: 1,
          shardFailures: 2,
        ),
        businessFailures: const {StreamOpenBusinessFailure.rejected},
        shardFailures: {StreamOpenShardFailure.probeTimeout, failure},
      ),
    );
    expect(message(StreamOpenShardFailure.outputInvalid), contains('输出异常'));
    for (final hint in [null, '  ', ' 嗅探超时（已跟进 2 层嵌套页） ']) {
      expect(message(StreamOpenShardFailure.resolveTimeout, hint),
          hint == null || hint.trim().isEmpty
              ? '在线播放准备超时（嗅探超时），请重试'
              : '在线播放准备超时（嗅探超时（已跟进 2 层嵌套页）），请重试');
    }
    expect(message(StreamOpenShardFailure.resolveTransport), contains('解析失败'));
  });
  test('page capture forwards the rule ad setting and preserves the hard limit', () {
    final args = WebViewPageRequest(
      sessionId: 'dom',
      url: Uri.parse('https://example.invalid'),
      adBlocker: false,
      timeoutMs: 5000,
      verificationTimeoutMs: 5000,
    ).toChannelArguments();
    expect(args['adBlocker'], isFalse);
    expect(args['initialTimeoutMs'] as int, lessThan(5000));
    expect(args['timeoutMs'], 5000);
  });
  for (final delay in [12300, 17900]) {
    testWidgets('verified output failover at ${delay}ms keeps matched sources', (tester) async {
      final rules = [
        for (final name in ['one', 'two', 'three']) source(name, api: true),
      ];
      final client = FakeRuleHttpClient(respond);
      final events = <String>[];
      final leases = FakeLeaseFactory();
      final result = openStreamPlayRequest(
        StreamPlayRequest(
          rules: rules,
          lifecycle: StreamOpenLifecycle(),
          work: fixtureWork(),
          episode: fixtureEpisode,
          httpClient: client,
          healthStore: StreamSourceHealthStore(),
          leaseFactory: leases.open,
          awaitUnloadBarrier: (c) async {
            events.add('unload');
          },
          open: (h) async {
            events.add('open');
            if (events.length == 1) {
              await Future<void>.delayed(Duration(milliseconds: delay));
              return false;
            }
            await h.release();
            return true;
          },
        ),
      );
      await tester.pump();
      await tester.pump(Duration(milliseconds: delay));
      await tester.pump();
      final r = await result;
      expect(r.opened, isTrue);
      expect(events, ['open', 'unload', 'open']);
      expect(r.stats.startedProbes, 3);
      expect(r.stats.unattemptedCandidates, 0);
      expect(r.stats.openAttempts, 2);
      expect(leases.releaseCalls, leases.issued);
    });
  }
  testWidgets('same source retains its next road while another probe is pending', (tester) async {
    final client = FakeRuleHttpClient((r) async {
      if (r.uri.host.startsWith('blocked')) return Completer<StreamRuleHttpResult>().future;
      if (r.stage == StreamRuleStageKind.chapter) return fixtureOk(fixtureChapterBody());
      if (r.stage == StreamRuleStageKind.play) {
        return fixtureOk('<video src="/media/${r.uri.pathSegments.last}.mp4"></video>');
      }
      return respond(r);
    });
    final leases = FakeLeaseFactory();
    var opens = 0;
    final result = openStreamPlayRequest(
      StreamPlayRequest(
        rules: [source('roads'), source('blocked')],
        lifecycle: StreamOpenLifecycle(),
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: client,
        healthStore: StreamSourceHealthStore(),
        leaseFactory: leases.open,
        open: (h) async {
          if (++opens == 1) return false;
          await h.release();
          return true;
        },
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 13));
    final r = await result;
    expect(r.opened, isTrue);
    expect(r.stats.unattemptedCandidates, greaterThanOrEqualTo(0));
    expect(opens, 2);
    expect(leases.issued, leases.releaseCalls);
  });
  testWidgets('19 sources allow a 4.9 second directory response', (tester) async {
    final client = FakeRuleHttpClient((r) async {
      if (r.stage == StreamRuleStageKind.search) {
        await Future<void>.delayed(const Duration(milliseconds: 4900));
      }
      return respond(r);
    });
    final lifecycle = StreamOpenLifecycle();
    final result = openStreamPlayRequest(
      StreamPlayRequest(
        rules: [for (var i = 0; i < 19; i++) source('s$i', api: true)],
        lifecycle: lifecycle,
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: client,
        healthStore: StreamSourceHealthStore(),
        leaseFactory: FakeLeaseFactory().open,
        open: (h) async {
          await h.release();
          return true;
        },
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 4900));
    lifecycle.cancel();
    await tester.pump(const Duration(seconds: 6));
    expect((await result).opened, isTrue);
  });
  testWidgets('warm order promotes sticky winner then API', (tester) async {
    final rules = [source('plain'), source('api', api: true), source('sticky')];
    final client = FakeRuleHttpClient(respond);
    final input = StreamEpisodeProbeInput(
      rules: rules,
      work: fixtureWork(),
      episode: fixtureEpisode,
      httpClient: client,
    );
    final cache = StreamCatalogCache()
      ..remember(catalogWorkKey(input), (
        ruleId: rules.last.document.id,
        revision: catalogRuleRevision(rules.last),
        workUrl: null,
        roadIndex: 0,
      ));
    final warm = StreamCatalogPreheat();
    warm.schedule(() async => input, cache: cache, health: StreamSourceHealthStore());
    await tester.pump(const Duration(milliseconds: 150));
    expect(client.requests.take(2).map((r) => r.uri.host), ['sticky.example.invalid', 'api.example.invalid']);
    warm.cancel();
  });
  test('an unmatched search cannot poison the next directory read', () async {
    final rule = source('shell');
    var bad = true;
    final client = FakeRuleHttpClient((r) => bad ? fixtureOk('<html></html>') : respond(r));
    final input = StreamEpisodeProbeInput(
      rules: [rule],
      work: fixtureWork(),
      episode: fixtureEpisode,
      httpClient: client,
    );
    Future<StreamEpisodeProbeOutcome> probe() => discoverCatalog(
      StreamEpisodeProbe(input, null),
      rule,
      StreamRequestCancellation(),
      catalogFor(input),
      refresh: false,
    );
    expect((await probe()).match, isNull);
    bad = false;
    expect((await probe()).match, isNotNull);
  });
  testWidgets('channel watchdog cancels a stalled capture without waiting for native reply', (tester) async {
    const channel = MethodChannel('fix2');
    final messenger = tester.binding.defaultBinaryMessenger;
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return Completer<Object?>().future;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final browser = MethodChannelWebViewSniffer(channel: channel);
    addTearDown(browser.dispose);
    final future = browser.capturePage(
      WebViewPageRequest(sessionId: 'fix2', url: Uri.parse('https://example.invalid/'), timeoutMs: 250),
    );
    await tester.pump(const Duration(milliseconds: 251));
    expect(calls, ['capturePage', 'cancelSession']);
    expect((await future).errorCode, 'timeout');
  });
}
