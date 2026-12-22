import 'package:vela_desktop/src/app/stream_directory_discovery.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';

import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/webview_media_sniffer.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';

import 'stream_startup_speedup_s1_test.dart' show Sniffer;
import 'stream_f1_v112_test.dart' show respond, source;
import 'stream_play_request_test.dart' hide main;

class _Capture extends Sniffer {
  _Capture(this.code);
  final String code;
  @override
  Future<WebViewPageResult> capturePage(WebViewPageRequest request) async =>
      WebViewPageResult.error(errorCode: code);
}

void main() {
  for (final code in ['challenge_detected', 'webview_iframe_failed:iframe:3']) {
    test('capture preserves $code before HTTP conversion', () async {
      final rule = source('capture', web: true);
      final request = StreamPlayRequest(
        rules: [rule], lifecycle: StreamOpenLifecycle(), work: fixtureWork(), episode: fixtureEpisode,
        httpClient: FakeRuleHttpClient((_) => const StreamRuleHttpResult.failure(StreamFetchStatus.httpError, statusCode: 403)),
        webViewSniffer: _Capture(code), open: (_) async => false,
      );
      final result = await openStreamPlayRequest(request);
      expect(result.opened, isFalse);
      if (code == 'challenge_detected') {
        expect(result.shardFailures, contains(StreamOpenShardFailure.challengeRequired));
      } else {
        expect(result.failureHint, contains('播放器嵌套页连接失败'));
        expect(result.failureHint, contains('3'));
      }
    });
  }

  test('direct hints require safe public mp4 or HLS and honor exclusions', () {
    Uri? hint(String url, [Set<String> excluded = const {}]) =>
        directMediaHint(Uri.parse(url), excludedMediaUrls: excluded);
    const good = 'https://media.example.invalid/a.MP4?q=1';
    expect(hint(good).toString(), good);
    expect(hint(good, {good}), isNull);
    for (final url in ['https://example.invalid/a?next=.mp4', 'http://127.0.0.1/a.mp4',
      'javascript:fake.mp4', 'https://user@example.invalid/a.m3u8', 'https://example.invalid/a.mp4#x']) {
      expect(hint(url), isNull, reason: url);
    }
  });
  test('manual road mismatch cannot consume a different speculative grant', () async {
    final rule = source('pinned', web: true);
    final http = FakeRuleHttpClient((r) => r.stage == StreamRuleStageKind.chapter
        ? fixtureOk(fixtureChapterBody())
        : r.stage == StreamRuleStageKind.play
            ? fixtureOk('<script>player_aaaa={"url":"/wrong.mp4"}</script>')
            : respond(r));
    final input = StreamEpisodeProbeInput(
      rules: [rule], work: fixtureWork(), episode: fixtureEpisode, httpClient: http,
    );
    final other = StreamEpisodeProbeInput(
      rules: [rule], work: fixtureWork(), episode: fixtureEpisode, httpClient: http, manualRoadIndex: 1,
    );
    final sourceBinding = StreamProbeSource(input, rule);
    addTearDown(sourceBinding.session.closeOwnedOnce);
    final match = (await StreamEpisodeProbe(input, null).runProbe(sourceBinding, StreamRequestCancellation())).match!;
    final warm = StreamNextEpisodePrefetcher();
    addTearDown(warm.dispose);
    expect(await warm.warmCurrent(other, match), isFalse);
    expect(warm.take(other), isNull);
    expect(http.requests, hasLength(2));
  });

  test('a warmed automatic directory cannot add fallbacks to a pinned output', () async {
    final rule = source('pinoutput', web: true);
    final http = FakeRuleHttpClient((r) => r.stage == StreamRuleStageKind.chapter
        ? fixtureOk(fixtureChapterBody())
        : r.stage == StreamRuleStageKind.play
            ? fixtureOk('<script>player_aaaa={"url":"/road${r.uri.pathSegments.last}.mp4"}</script>')
            : respond(r));
    final input = StreamEpisodeProbeInput(
      rules: [rule], work: fixtureWork(), episode: fixtureEpisode, httpClient: http,
    );
    final binding = StreamProbeSource(input, rule);
    addTearDown(binding.session.closeOwnedOnce);
    final match = (await StreamEpisodeProbe(input, null).runProbe(binding, StreamRequestCancellation())).match!;
    expect(match.fallbackChapterSelections, isNotEmpty);
    final warm = StreamNextEpisodePrefetcher();
    addTearDown(warm.dispose);
    final request = StreamPlayRequest(
      rules: [rule], lifecycle: StreamOpenLifecycle(), work: fixtureWork(), episode: fixtureEpisode,
      manualRoadIndex: 0, httpClient: http, prefetcher: warm,
      leaseFactory: FakeLeaseFactory().open, open: (_) async => false,
    );
    expect(await warm.warmCurrent(request, match), isTrue);
    final result = await openStreamPlayRequest(request);
    expect(result.stats.openAttempts, 1);
    expect(http.requests, hasLength(3));
  });

  for (final mode in ['mp4', 'm3u8', 'api', 'video', 'config', 'script', 'private']) {
    test('HTTP-only detail warmup $mode', () async {
      final rule = source('warm', web: true, api: mode == 'api');
      final browser = Sniffer();
      final leases = FakeLeaseFactory();
      final prefetcher = StreamNextEpisodePrefetcher();
      addTearDown(prefetcher.dispose);
      final http = FakeRuleHttpClient((r) {
        if (r.stage != StreamRuleStageKind.play || mode == 'api') return respond(r);
        return fixtureOk(switch (mode) {
          'video' => '<video src="/bad.mp4"></video>',
          'config' => '<script>config={"url":"/bad.mp4"}</script>',
          'script' => '<script>player_aaaa={url:eval("bad")}</script>',
          'private' => '<script>player_aaaa={"url":"http://127.0.0.1/a.mp4"}</script>',
          _ => '<script>var player_aaaa={"url":"/movie.$mode"}</script>',
        });
      });
      final request = StreamPlayRequest(
        rules: [rule], lifecycle: StreamOpenLifecycle(), work: fixtureWork(), episode: fixtureEpisode,
        httpClient: http, webViewSniffer: browser, prefetcher: prefetcher, leaseFactory: leases.open,
        open: (h) async {
          await h.release();
          return true;
        },
      );
      final binding = StreamProbeSource(request, rule);
      addTearDown(binding.session.closeOwnedOnce);
      final match = (await StreamEpisodeProbe(request, null).runProbe(binding, StreamRequestCancellation())).match!;
      final hit = await prefetcher.warmCurrent(request, match);
      expect(hit, ['mp4', 'm3u8', 'api'].contains(mode));
      expect(leases.issued, 0);
      expect(http.requests, hasLength(3));
      if (hit) {
        expect((await openStreamPlayRequest(request)).opened, isTrue);
        expect(leases.issued, 1);
        expect(http.requests, hasLength(3));
      }
      expect(browser.started, isEmpty);
    });
  }
}
