import 'dart:async';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart' show StreamRuleHttpResult;
import 'package:vela_desktop/src/media/stream_rule_resolution.dart' show routedStreamBrowser;
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';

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
  testWidgets('P1-01 raw channel calls have opaque isolated scopes', (tester) async {
    const channel = MethodChannel('test/raw-scopes');
    final browser = MethodChannelWebViewSniffer(channel: channel);
    addTearDown(browser.dispose);
    final scopes = <Object?>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      scopes.add(call.arguments['browserScope']);
      return {'errorCode': 'no_media'};
    });
    final url = Uri.https('fixture.example.test', '/');
    await browser.capturePage(WebViewPageRequest(sessionId: 'one', url: url));
    await browser.sniff(WebViewSniffRequest(sessionId: 'two', url: url));
    expect(scopes, everyElement(matches(RegExp(r'^[a-f0-9]{64}$'))));
    expect(scopes.toSet(), hasLength(2));
  });
  testWidgets('P1-01 opaque scopes separate rules and preserve same-rule reuse', (tester) async {
    const channel = MethodChannel('test/scopes');
    final browser = routedStreamBrowser(MethodChannelWebViewSniffer(channel: channel));
    addTearDown(browser.dispose);
    final scopes = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      scopes.add(call.arguments['browserScope'] as String);
      return {'errorCode': 'no_media'};
    });
    for (final name in ['first', 'second', 'second']) {
      final rule = fixtureCompile(fixtureRulePayload(name: name));
      await runZoned(() => browser.sniff(WebViewSniffRequest(sessionId: name, url: rule.baseUri!)),
          zoneValues: {StreamAddressPolicy: const StreamAddressPolicy.desktop().forRule(StreamRuleRoute(rule))});
    }
    expect(scopes, hasLength(3));
    expect(scopes.first, matches(RegExp(r'^[a-f0-9]{64}$')));
    expect(scopes.first, isNot(scopes[1]));
    expect(scopes.last, scopes[1]);
  });

  for (final capture in [true, false]) {
    testWidgets('P1-02 cancel during route resolution capture=$capture', (tester) async {
      const channel = MethodChannel('test/routed');
      final browser = routedStreamBrowser(MethodChannelWebViewSniffer(channel: channel));
      addTearDown(browser.dispose);
      final sent = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
        sent.add(call.method);
        return {'errorCode': 'no_media'};
      });
      final route = StreamRuleRoute(source('cancel'));
      final uri = route.rule.baseUri!;
      final pending = runZoned(() => capture
          ? browser.capturePage(WebViewPageRequest(sessionId: 'late', url: uri))
          : browser.sniff(WebViewSniffRequest(sessionId: 'late', url: uri)),
          zoneValues: {StreamAddressPolicy: const StreamAddressPolicy.desktop().forRule(route)});
      await browser.cancelSession('late');
      await pending;
      expect(sent.where((m) => m != 'cancelSession'), isEmpty);
    });
  }


  for (final directory in [true, false]) {
    for (final error in ['timeout', 'site_blocked', 'watchdog', 'closed']) {
      testWidgets('verification depth $directory $error', (tester) async {
        const channel = MethodChannel('test/verification-depth');
        final host = MethodChannelWebViewSniffer(channel: channel);
        addTearDown(host.dispose);
        final messenger = tester.binding.defaultBinaryMessenger;
        final pending = Completer<Object?>();
        late String id;
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'showChallengeWindow') return true;
          if (call.method == 'cancelSession') {
            if (!pending.isCompleted) pending.complete({'errorCode': 'cancelled', 'iframeDepth': 2});
            return true;
          }
          id = call.arguments['sessionId'] as String;
          return pending.future;
        });
        final future = openStreamPlayRequest(StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(), rules: [source('depth', web: !directory)],
          work: fixtureWork(), episode: fixtureEpisode,
          httpClient: FakeRuleHttpClient((r) => directory && r.stage == StreamRuleStageKind.search
              ? const StreamRuleHttpResult.failure(StreamFetchStatus.httpError, statusCode: 403) : respond(r)),
          webViewSniffer: host, webViewTimeout: const Duration(seconds: 1), open: (_) async => false,
        ));
        await tester.pump();
        await messenger.handlePlatformMessage(channel.name, const StandardMethodCodec()
            .encodeMethodCall(MethodCall('challengeRequired', {'sessionId': id, if (error == 'closed') 'iframeDepth': 2})), (_) {});
        await tester.pump();
        if (error == 'closed') {
          await messenger.handlePlatformMessage(channel.name, const StandardMethodCodec()
              .encodeMethodCall(MethodCall('challengeWindowClosed', {'sessionId': id})), (_) {});
        } else if (error != 'watchdog') {
          pending.complete({'errorCode': error, 'iframeDepth': 2});
        }
        await tester.pump(const Duration(seconds: 3));
        final message = StreamSessionBinding.failureMessage(await future);
        expect(message, contains('2'));
        expect(message, contains(error == 'site_blocked' ? '拦截' : '验证'));
      });
    }
  }
  testWidgets('P1-14 watchdog drains native depth before returning a timeout', (tester) async {
    const channel = MethodChannel('test/depth');
    final host = MethodChannelWebViewSniffer(channel: channel);
    addTearDown(host.dispose);
    final pending = <String, Completer<Object?>>{};
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      final id = call.arguments['sessionId'] as String;
      if (call.method == 'cancelSession') {
        final reply = pending.remove(id);
        if (reply != null) {
          Timer(const Duration(milliseconds: 10), () {
            reply.complete({'errorCode': 'cancelled', 'iframeDepth': 2});
          });
        }
        return true;
      }
      return (pending[id] = Completer<Object?>()).future;
    });
    final result = openStreamPlayRequest(StreamPlayRequest(
      lifecycle: StreamOpenLifecycle(),
      rules: [source('early', web: true), source('late', web: true)],
      work: fixtureWork(), episode: fixtureEpisode,
      httpClient: FakeRuleHttpClient(respond), webViewSniffer: host,
      webViewTimeout: const Duration(seconds: 1), open: (_) async => false,
    ));
    await tester.pump();
    expect(pending, hasLength(2));
    await tester.pump(const Duration(seconds: 3));
    expect((await result).failureHint, contains('已跟进 2 层嵌套页'));
    expect(pending, isEmpty);
  });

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
