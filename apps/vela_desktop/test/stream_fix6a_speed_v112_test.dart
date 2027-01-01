import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/app/stream_directory_discovery.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play/probe_coordinator.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/config/versioned_file_store.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/stream_source_health_store.dart';
import 'package:vela_desktop/src/media/webview_media_sniffer.dart';

import 'stream_f1_v112_test.dart' show respond, source;
import 'stream_play_request_test.dart' hide main;
import 'stream_startup_speedup_s1_test.dart' show Sniffer;

class _Browser extends Sniffer {
  final first = Completer<void>();
  final events = <String>[];
  final budgets = <int>[];
  bool capturing = false;
  bool overlapped = false;
  bool stallFirst = false;
  bool noMedia = false;
  final cancelAck = Completer<void>();

  @override
  Future<void> cancelSession(String sessionId) async {
    await super.cancelSession(sessionId);
    if (stallFirst) await cancelAck.future;
  }

  @override
  Future<WebViewPageResult> capturePage(WebViewPageRequest request) async {
    events.add('capture ${request.url.host.split('.').first}');
    overlapped |= capturing;
    capturing = true;
    await first.future;
    capturing = false;
    return const WebViewPageResult.error(errorCode: 'no_media');
  }

  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest request) async {
    events.add('sniff ${request.url.host.split('.').first}');
    overlapped |= capturing;
    budgets.add(request.timeoutMs);
    if (noMedia) return const WebViewSniffResult.error(errorCode: 'no_media');
    if (stallFirst && budgets.length == 1) return pending.future;
    return const WebViewSniffResult.found(mediaUrl: 'https://media.example.invalid/episode.mp4', mediaKind: StreamMediaKind.mp4);
  }
}

StreamPlayRequest _play(
  List<CompiledStreamRule> rules,
  FakeRuleHttpClient client,
  _Browser browser, {
  String? manual,
  StreamStartupTimingCallback? timing,
  StreamSourceHealthStore? health,
}) => StreamPlayRequest(
  lifecycle: StreamOpenLifecycle(),
  rules: rules,
  work: fixtureWork(),
  episode: fixtureEpisode,
  httpClient: client,
  webViewSniffer: browser,
  manualRuleId: manual,
  healthStore: health ?? StreamSourceHealthStore(),
  onStartupTiming: timing,
  leaseFactory: FakeLeaseFactory().open,
  open: (handoff) async {
    await handoff.release();
    return true;
  },
);

void main() {
  test('lazy disk checkpoint ranks the first play after restart without leaking rule ids', () async {
    final dir = await Directory.systemTemp.createTemp('fix6a-health-');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/health.json');
    StreamSourceHealthStore restart() => StreamSourceHealthStore(
      storage: VersionedFileStore(fileName: 'health.json', schemaVersion: 1, file: file),
    );
    final rules = [source('unknown', api: true), source('learned', web: true)];
    final id = rules.last.document.id;
    final seed = restart()..record(id, succeeded: true, elapsedMs: 5000);
    expect(await file.exists(), isFalse);
    await seed.flush();
    expect(await file.readAsString(), isNot(contains(id)));
    final restored = restart();
    final client = FakeRuleHttpClient(
      (r) => r.uri.host.startsWith('unknown') ? Completer<StreamRuleHttpResult>().future : respond(r),
    );
    final request = _play(rules, client, _Browser(), health: restored);
    expect(restored.read(id).attempts, 0);
    expect((await openStreamPlayRequest(request)).opened, isTrue);
    expect(client.requests.first.uri.host, 'learned.example.invalid');
    expect(restored.read(id).successes, 2);
    final next = restart();
    await next.load();
    expect(next.read(id).successes, 2);
  });

  test('cancellation during cold restore never dispatches a probe', () async {
    final dir = await Directory.systemTemp.createTemp('fix6a-cancel-');
    addTearDown(() => dir.delete(recursive: true));
    final history = StreamSourceHealthStore(
      storage: VersionedFileStore(fileName: 'health.json', schemaVersion: 1, directory: dir),
    );
    final client = FakeRuleHttpClient(respond);
    final request = _play([source('one')], client, _Browser(), health: history);
    final result = openStreamPlayRequest(request);
    request.lifecycle.cancel();
    expect((await result).outcome, StreamOpenOutcome.cancelled);
    await history.load();
    expect(client.requests, isEmpty);
  });

  test('reliable 2-8s sources outrank unknown and catalog misses even after restore', () {
    final history = StreamSourceHealthStore();
    for (var i = 0; i < 10; i++) {
      history.record('missing', succeeded: false, elapsedMs: 3, failure: StreamSourceFailure.catalogMiss);
      history.record('five', succeeded: true, elapsedMs: 5000);
      history.record('two', succeeded: true, elapsedMs: 2000);
      history.record('eight', succeeded: i >= 3, elapsedMs: 8000);
      history.record('dead', succeeded: false, elapsedMs: 6000);
    }
    history.record('timeout', succeeded: false, elapsedMs: 6000);
    final restored = StreamSourceHealthStore()..restore(history.checkpoint());
    for (final store in [history, restored]) {
      expect(store.read('missing').cooldownUntil, isNull);
      expect(store.read('missing').attempts, 0);
      expect(store.read('five').score, greaterThan(store.read('unknown').score));
      expect(store.read('five').score, greaterThan(store.read('missing').score));
      expect(store.rank(['unknown', 'dead', 'missing', 'eight', 'five', 'two', 'timeout'], (s) => s), [
        'two',
        'five',
        'eight',
        'unknown',
        'missing',
        'timeout',
        'dead',
      ]);
    }
  });

  test('a completed sniff with no media is a rule failure, distinct from a catalog miss', () async {
    final rule = source('empty', web: true);
    final history = StreamSourceHealthStore();
    final request = _play([rule], FakeRuleHttpClient(respond), _Browser()..noMedia = true, health: history);
    expect((await openStreamPlayRequest(request)).opened, isFalse);
    expect(history.read(rule.document.id).score, lessThan(history.read('unknown').score));
  });

  test('matched WebView GET skips static play fetch and keeps single-source budget', () async {
    final client = FakeRuleHttpClient((r) => r.stage == StreamRuleStageKind.play ? fixtureOk('<html/>') : respond(r));
    final browser = _Browser();
    final result = await openStreamPlayRequest(_play([source('one', web: true)], client, browser));
    expect(result.opened, isTrue);
    expect(browser.events, ['sniff one']);
    expect(client.requests.map((r) => r.stage), [StreamRuleStageKind.search, StreamRuleStageKind.chapter]);
    expect(browser.budgets.single, greaterThan(9000));
  });

  testWidgets('ready sniff passes a queued capture without preempting its active owner', (tester) async {
    final browser = _Browser();
    final client = FakeRuleHttpClient((r) {
      if (!r.uri.host.startsWith('ready')) {
        return const StreamRuleHttpResult.failure(StreamFetchStatus.httpError, statusCode: 403);
      }
      return r.stage == StreamRuleStageKind.play ? fixtureOk('<html/>') : respond(r);
    });
    final request = _play(
      [
        for (final id in ['first', 'queued', 'ready']) source(id, web: true),
      ],
      client,
      browser,
    );
    final result = openStreamPlayRequest(request);
    await tester.pump();
    expect(browser.events, ['capture first']);
    browser.first.complete();
    await tester.pump();
    expect((await result).opened, isTrue);
    expect(browser.events.take(2), ['capture first', 'sniff ready']);
    expect(browser.overlapped, isFalse);
    expect(browser.budgets.single, inInclusiveRange(4900, 6000));
  });

  testWidgets('warm four HTTP directories after filtering, reuse even the fourth on click', (tester) async {
    final browser = _Browser();
    final rules = [source('skip', web: true), for (var i = 1; i <= 5; i++) source('http$i')];
    final client = FakeRuleHttpClient(respond);
    final input = StreamEpisodeProbeInput(rules: rules, work: fixtureWork(), episode: fixtureEpisode, httpClient: client);
    final warm = StreamCatalogPreheat();
    addTearDown(warm.cancel);
    warm.schedule(() async => input, health: StreamSourceHealthStore());
    await tester.pump(const Duration(milliseconds: 150));
    expect(client.requests, hasLength(8));
    for (final stage in [StreamRuleStageKind.search, StreamRuleStageKind.chapter]) {
      expect(client.requests.where((r) => r.stage == stage).map((r) => r.uri.host), [
        for (var i = 1; i <= 4; i++) 'http$i.example.invalid',
      ]);
    }
    final records = <StreamStartupTimingRecord>[];
    final result = await openStreamPlayRequest(_play(rules, client, browser, manual: rules[4].document.id, timing: records.add));
    expect(result.opened, isTrue);
    expect(client.requests, hasLength(9));
    expect(client.requests.last.stage, StreamRuleStageKind.play);
    expect(records.single.catalogCacheHit, isTrue);
    expect([records.single.searchMs, records.single.chapterMs], [0, 0]);
    expect(browser.events, isEmpty);
  });

  testWidgets('superseded sniff waits for cancellation acknowledgement and drops stale tickets', (tester) async {
    final browser = _Browser()..stallFirst = true;
    final first = _play([source('one', web: true), source('stale', web: true)], FakeRuleHttpClient(respond), browser);
    final old = openStreamPlayRequest(first);
    await tester.pump();
    expect(browser.events, ['sniff one']);
    first.lifecycle.cancel();
    final next = openStreamPlayRequest(_play([source('next', web: true)], FakeRuleHttpClient(respond), browser));
    await tester.pump();
    final beforeAck = [...browser.events];
    browser.cancelAck.complete();
    await tester.pump();
    expect((await old).outcome, StreamOpenOutcome.cancelled);
    expect((await next).opened, isTrue);
    expect(browser.cancelled, hasLength(1));
    expect(beforeAck, ['sniff one']);
    expect(browser.events, ['sniff one', 'sniff next']);
  });

  testWidgets('leaving a work cancels all four outstanding HTTP preheats', (tester) async {
    final blocked = Completer<StreamRuleHttpResult>();
    final client = FakeRuleHttpClient((_) => blocked.future);
    final warm = StreamCatalogPreheat();
    warm.schedule(
      () async => StreamEpisodeProbeInput(
        rules: [for (var i = 0; i < 6; i++) source('cold$i')],
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: client,
      ),
      workId: 'leave',
    );
    await tester.pump(const Duration(milliseconds: 150));
    StreamCatalogPreheat.cancelWork('leave');
    await tester.pump();
    expect(client.cancellations, hasLength(4));
    expect(client.cancellations.every((token) => token.isCancelled), isTrue);
  });

  test('a learned five-second source gets the first sniff in a 19-rule race', () async {
    final rules = [for (var i = 0; i < 19; i++) source('rule$i', web: true)];
    final history = StreamSourceHealthStore()..record(rules.last.document.id, succeeded: true, elapsedMs: 5000);
    final browser = _Browser();
    final client = FakeRuleHttpClient(respond);
    final records = <StreamStartupTimingRecord>[];
    final result = await openStreamPlayRequest(_play(rules, client, browser, health: history, timing: records.add));
    expect(result.opened, isTrue);
    expect(result.stats.openAttempts, 1);
    expect(browser.events.first, 'sniff rule18');
    expect(browser.budgets.first, 6000);
    expect(records.singleWhere((r) => r.succeeded).raceWinnerIndex, 18);
    expect(client.requests.where((r) => r.stage == StreamRuleStageKind.play), isEmpty);
  });

  testWidgets('four stalled directories cannot starve a fifth fast match', (tester) async {
    final blocked = Completer<StreamRuleHttpResult>();
    final client = FakeRuleHttpClient((r) => r.uri.host.startsWith('fast') ? respond(r) : blocked.future);
    final request = _play(
      [for (var i = 1; i <= 4; i++) source('dead$i', api: true), source('fast', api: true)],
      client,
      _Browser(),
    );
    final result = openStreamPlayRequest(request);
    await tester.pump();
    request.lifecycle.cancel();
    await tester.pump();
    expect((await result).opened, isTrue);
  });
}
