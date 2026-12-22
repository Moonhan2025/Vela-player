import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/webview_media_sniffer.dart';

import 'stream_f1_v112_test.dart' show respond, source;
import 'stream_play_request_test.dart' hide main;
import 'stream_startup_speedup_s1_test.dart' show Sniffer;

class _Dual extends Sniffer implements ConcurrentWebViewSniffer {
  @override
  int get maxConcurrentSessions => 2;
  final calls = <Completer<WebViewSniffResult>>[];
  final interactive = <bool>[];
  final ack = Completer<void>();

  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest request) {
    started.add(request.sessionId);
    interactive.add(request.interactiveChallengeAllowed);
    calls.add(Completer<WebViewSniffResult>());
    return calls.last.future;
  }

  @override
  Future<void> cancelSession(String sessionId) {
    cancelled.add(sessionId);
    return ack.future;
  }
}

StreamPlayRequest _play(StreamWebViewSniffer browser, List<String> names) => StreamPlayRequest(
  lifecycle: StreamOpenLifecycle(),
  rules: [for (final name in names) source(name, web: true)],
  work: fixtureWork(), episode: fixtureEpisode,
  httpClient: FakeRuleHttpClient(respond), webViewSniffer: browser,
  leaseFactory: FakeLeaseFactory().open,
  open: (handoff) async {
    await handoff.release();
    return true;
  },
);

const _found = WebViewSniffResult.found(
  mediaUrl: 'https://media.example.invalid/episode.mp4', mediaKind: StreamMediaKind.mp4,
);

void main() {
  testWidgets('two slots, winner cancels loser, third queued, slow drain stays isolated', (tester) async {
    final browser = _Dual();
    final first = openStreamPlayRequest(_play(browser, ['one', 'two', 'three']));
    await tester.pump();
    expect(browser.interactive, [false, false]);
    browser.calls.first.complete(_found);
    await tester.pump();
    expect(browser.cancelled, contains(browser.started[1]));
    expect((await first).opened, isTrue);
    final count = browser.calls.length;
    final next = openStreamPlayRequest(_play(browser, ['four', 'five']));
    await tester.pump(const Duration(milliseconds: 450));
    // A URL alone cannot decide the race. C may use A's slot during
    // lease validation, then both B and C must drain before the next race.
    expect(count, 3);
    expect(browser.cancelled, containsAll(browser.started.skip(1)));
    expect(browser.calls.length, count);
    browser.ack.complete();
    await tester.pump();
    expect(browser.calls.length, count + 2);
    browser.calls.last.complete(_found);
    await tester.pump();
    expect((await next).opened, isTrue);
  });

  testWidgets('channel owners share capacity and dispose cancels only owned requests', (tester) async {
    const channel = MethodChannel('test/pool');
    final pending = <String, Completer<Object?>>{};
    final cancelled = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      final id = (call.arguments as Map)['sessionId'] as String;
      if (call.method == 'cancelSession') {
        cancelled.add(id);
        return true;
      }
      return (pending[id] = Completer<Object?>()).future;
    });
    final hosts = List.generate(3, (_) => MethodChannelWebViewSniffer(channel: channel));
    final requests = [for (var i = 0; i < 3; i++) _play(hosts[i], ['source$i'])];
    final tasks = <Future<StreamOpenResult>>[];
    for (final request in requests) {
      tasks.add(openStreamPlayRequest(request));
      await tester.pump();
    }
    expect(pending, hasLength(2));
    final closed = hosts.first.dispose();
    await tester.pump(const Duration(milliseconds: 500));
    expect(cancelled, [pending.keys.first]);
    expect(pending, hasLength(2));
    pending.values.first.complete({'errorCode': 'cancelled'});
    await tester.pump();
    await closed;
    expect(pending, hasLength(3));
    for (final call in pending.values.skip(1)) {
      call.complete({'errorCode': 'no_media'});
    }
    await tester.pump();
    await Future.wait(tasks);
    for (final host in hosts) {
      await host.dispose();
    }
  });
}
