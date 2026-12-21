import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/app/multi_source_playback_coordinator.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/webview_media_sniffer.dart';

import 'stream_startup_speedup_s1_test.dart' hide main;

class _Sniffer extends Sniffer {
  bool holdSecond = false;
  final attempts = <WebViewSniffRequest>[];
  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest request) {
    attempts.add(request);
    if (attempts.length == 1 || holdSecond) return super.sniff(request);
    return Future.value(
      const WebViewSniffResult.found(mediaUrl: 'https://two.example.test/episode.mp4', mediaKind: StreamMediaKind.mp4),
    );
  }
}

class _NoOpen extends Fake implements MultiSourcePlaybackCoordinator {
  @override
  bool Function() cancelPendingOpen() =>
      () => true;
}

void main() {
  testWidgets('automatic second dynamic source takes released slot, timeout demotes first', (tester) async {
    final web = _Sniffer();
    final s = Scenario()..sniffer = web;
    s.client.page = (_) => '<html></html>';
    final rules = [rule('one', web: true), rule('two', web: true)];
    final opening = openStreamPlayRequest(s.request(rules));
    await tester.pump();
    await tester.pump(const Duration(seconds: 6));
    expect(web.attempts, hasLength(1));
    await tester.pump(const Duration(seconds: 1));
    expect(web.cancelled, web.started);
    expect(web.attempts.last.timeoutMs, inInclusiveRange(6000, 7000));
    expect(web.attempts.map((r) => r.url.host), ['one.example.test', 'two.example.test']);
    expect(web.attempts.first.timeoutMs, inInclusiveRange(6000, 7000));
    expect((await opening).opened, isTrue);
    expect(s.health.read(rules.first.document.id).consecutiveFailures, 1);
    expect(s.request(rules).rules.first, rules.last);
    expect(s.timings.first.failureCode, 'webview_timeout');
    expect(s.handoffs, hasLength(1));
    await s.handoffs.single.release();
  });

  test('a rejected player open does not reward a failing source', () async {
    final s = Scenario();
    final r = s.request([rule('broken')]);
    final outcome = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: r.lifecycle,
        rules: r.rules,
        work: r.work,
        episode: r.episode,
        httpClient: r.httpClient,
        healthStore: s.health,
        leaseFactory: r.leaseFactory,
        open: (_) async => false,
      ),
    );
    expect(outcome.opened, isFalse);
    expect(s.health.read(r.rules.single.document.id).consecutiveFailures, 1);
  });

  testWidgets('a static hit from a second WebView rule beats a stalled first rule', (tester) async {
    final web = _Sniffer();
    final s = Scenario()..sniffer = web;
    s.client.page = (uri) =>
        uri.host.startsWith('two.') ? '<script>var player_aaaa={"url":"/ready.mp4"};</script>' : '<html></html>';
    final opening = openStreamPlayRequest(s.request([rule('one', web: true), rule('two', web: true)]));
    await tester.pump();
    expect(s.grants.single.path, '/ready.mp4');
    expect((await opening).opened, isTrue);
    expect(web.attempts.where((r) => r.url.host.startsWith('two.')), isEmpty);
    await s.handoffs.single.release();
  });

  testWidgets('manual lock retains the full WebView deadline', (tester) async {
    final web = _Sniffer();
    final s = Scenario()..sniffer = web;
    s.client.page = (_) => '<html></html>';
    final rules = [rule('one', web: true), rule('two', web: true)];
    s.manual = rules.first.document.id;
    final opening = openStreamPlayRequest(s.request(rules));
    await tester.pump();
    await tester.pump(const Duration(seconds: 7));
    // The configured resolve slice, not a new 90s timer at the channel.
    expect(web.attempts.single.timeoutMs, inInclusiveRange(9000, 10000));
    expect(web.cancelled, isEmpty);
    s.lifecycle.cancel();
    await tester.pump();
    await opening;
    expect(s.health.read(s.manual!).attempts, 0);
  });

  testWidgets('WebView rule accepts HTTP before 1200ms and accepts a raw signed link', (tester) async {
    final web = _Sniffer();
    final s = Scenario()..sniffer = web;
    final gate = Completer<void>();
    s.client.wait = (uri) async {
      if (uri.path.startsWith('/play/')) await gate.future;
    };
    s.client.page = (_) => 'https://one.example.test/movie.m3u8?a=1&b=2';
    final opening = openStreamPlayRequest(s.request([rule('one', web: true)]));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1199));
    gate.complete();
    await tester.pump();
    expect(web.attempts, isEmpty);
    expect((await opening).opened, isTrue);
    expect(s.grants.single.query, 'a=1&b=2');
    expect(s.client.requests.where((u) => u.path.startsWith('/play/')), hasLength(1));
    await s.handoffs.single.release();
  });

  testWidgets('unlocked chapter passes all 14 sources and reports actual slot owner', (tester) async {
    final web = _Sniffer();
    final s = Scenario()..sniffer = web;
    s.client.page = (_) => '<html></html>';
    web.holdSecond = true;
    final req = s.request(List.generate(14, (i) => rule('fixture$i', web: true)));
    final binding = StreamSessionBinding(
      coordinator: _NoOpen(),
      onFeedback: (_) {},
      httpClient: s.client,
      webViewSniffer: web,
      leaseFactory: req.leaseFactory,
    );
    final opening = binding.play(
      StreamPlayIntent(
        workId: 'series-target',
        selectedEpisode: req.episode,
        chapters: [StreamPlayChapter(episode: req.episode, query: req.work, displayTitle: '1', seriesTitle: 'Example')],
        rules: req.rules,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    expect(binding.activePlayPhase!.label, contains('1/14'));
    expect(binding.activePlayPhase!.label, contains('Source fixture0'));
    await tester.pump(const Duration(seconds: 4));
    expect(binding.activePlayPhase!.label, contains('2/14'));
    expect(binding.activePlayPhase!.label, contains('Source fixture1'));
    binding.cancelPending();
    await tester.pump();
    await opening;
    binding.dispose();
  });
}
