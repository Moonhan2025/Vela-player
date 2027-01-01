import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/playback_event_coordinator.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_media_lease.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_episode_match.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_import.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/stream_source_health_store.dart';
import 'package:vela_desktop/src/media/webview_media_sniffer.dart';
import 'package:vela_desktop/src/playback/libmpv_plan_b_player_backend.dart';

import 'control_center_ui_test.dart' show ControlCenterFakeSurfaceHost;

import 'stream_play_request_test.dart' hide main;

CompiledStreamRule rule(String name, {bool web = false}) => const StreamRuleImporter()
    .importPayload({
      'name': 'Source $name',
      'userAgent': 'VelaFixture/1.0',
      'version': '7',
      'enabled': true,
      'baseUrl': 'https://$name.example.test',
      'searchMode': 'xpath',
      'searchURL': '/search?q=@keyword',
      'searchList': '//li',
      'searchName': './span/text()',
      'searchResult': './a/@href',
      'chapterMode': 'xpath',
      'chapterRoads': '//div',
      'chapterResult': './a',
      'useWebview': web,
    })
    .entries
    .single
    .compiled!;

class Client implements StreamRuleHttpClient {
  final requests = <Uri>[];
  final tokens = <StreamRequestCancellation>[];
  Future<void> Function(Uri)? wait;
  String Function(Uri) page = (_) => '<video src="/video.mp4"></video>';
  @override
  Future<StreamRuleHttpResult> send(
    StreamRuleTransportRequest request, {
    required StreamRequestCancellation cancellation,
  }) async {
    final uri = request.uri;
    requests.add(uri);
    tokens.add(cancellation);
    await wait?.call(uri);
    return StreamRuleHttpResult.success(
      StreamRuleTransportResponse(
        statusCode: 200,
        finalUri: uri,
        bodyText: switch (uri.path) {
          '/search' => '<root><li><span>Example</span><a href="/work">x</a></li></root>',
          '/work' => '<root><div><a href="/play/1">第1集</a><a href="/play/2">第2集</a></div></root>',
          _ => page(uri),
        },
      ),
    );
  }
}

class Sniffer extends StreamWebViewSniffer {
  final started = <String>[], cancelled = <String>[];
  final pending = Completer<WebViewSniffResult>();
  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest request) {
    started.add(request.sessionId);
    return pending.future;
  }

  @override
  Future<void> cancelSession(String sessionId) async {
    cancelled.add(sessionId);
  }

  @override
  Future<bool> showChallengeWindow(String sessionId) async => false;
  @override
  Future<void> hideChallengeWindow(String sessionId) async {}
}

class _HttpPageSniffer extends Sniffer {
  _HttpPageSniffer(this.body);
  final String Function(WebViewPageRequest) body;
  final pageRequests = <WebViewPageRequest>[];

  @override
  Future<WebViewPageResult> capturePage(WebViewPageRequest request) async {
    pageRequests.add(request);
    final html = body(request);
    return WebViewPageResult.page(html: html, text: html, finalUrl: request.url, statusCode: 200);
  }

  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest request) => PageFallbackSniffer(body).sniff(request);
}

class Scenario {
  final client = Client();
  final lifecycle = StreamOpenLifecycle();
  final handoffs = <StreamPlayOpenHandoff>[];
  final released = <String>[];
  final grants = <Uri>[];
  final timings = <StreamStartupTimingRecord>[];
  final tokens = <StreamRequestCancellation>[];
  Future<void> Function(Uri)? wait;
  Sniffer? sniffer;
  final health = StreamSourceHealthStore();
  String? manual;
  StreamNextEpisodePrefetcher? prefetcher;
  DateTime now = DateTime.utc(2026);
  StreamPlayRequest request(List<CompiledStreamRule> rules, {int episode = 1}) => StreamPlayRequest(
    lifecycle: lifecycle,
    rules: rules,
    healthStore: health,
    clock: () => now,
    prefetcher: prefetcher,
    next: episode == 1
        ? (
            episode: LogicalEpisodeKey('series-target', 's01e02'),
            work: const StreamEpisodeQuery(aliases: ['Example'], seasonNumber: 1, episodeNumber: 2),
          )
        : null,
    manualRuleId: manual,
    work: StreamEpisodeQuery(
      aliases: const ['Example'],
      seasonNumber: 1,
      kind: StreamEpisodeKind.episode,
      episodeNumber: episode,
    ),
    episode: LogicalEpisodeKey('series-target', 's01e0$episode'),
    httpClient: client,
    webViewSniffer: sniffer,
    onStartupTiming: timings.add,
    leaseFactory: (grant, {required transport, required addressPolicy, required cancellation}) async {
      final uri = grant.mediaUri;
      grants.add(uri);
      tokens.add(cancellation);
      await wait?.call(uri);
      return StreamPlayIssuedLease(
        uri: Uri.parse('http://127.0.0.1/play'),
        release: () async {
          released.add(uri.host);
        },
      );
    },
    open: (handoff) async {
      handoffs.add(handoff);
      return true;
    },
  );
}

class _Headless extends ControlCenterFakeSurfaceHost {
  @override
  VideoSurfaceMode get mode => VideoSurfaceMode.texture;
  @override
  Future<int?> acquireNativeHandle() async => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (const bool.fromEnvironment('VELA_S1_NATIVE')) {
    test('real libmpv restores all four local defaults after HTTP', () async {
      final root = Platform.environment['VELA_QA_ROOT']!;
      final backend = LibmpvPlanBPlayerBackend(surfaceHost: _Headless());
      addTearDown(backend.dispose);
      await backend.initialize(
        PlayerBackendConfig(
          libmpvPath: '$root/dev/libmpv-2.dll',
          vo: 'null',
          gpuApi: 'vulkan',
          audioOutput: 'null',
          hwdec: 'no',
        ),
      );
      final local = MediaOpenRequest(uri: '$root/slow-pq-5s.mkv', autoPlay: false);
      final bytes = await File(local.uri).readAsBytes();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((r) async {
        r.response.add(bytes);
        await r.response.close();
      });
      final url = 'http://127.0.0.1:${server.port}/fixture.mkv';
      Future<Map<String, String?>> read() async => {
        for (final key in LibmpvPlanBPlayerBackend.networkOptions(url).keys)
          key.split('/').last: await backend.getEngineProperty(key.split('/').last),
      };
      await backend.open(local);
      final before = await read();
      // Use a real loopback backend behind the lease seam. Hold source 1
      // indefinitely and time from request dispatch through file-loaded/video.
      final stalled = Completer<void>();
      final client = Client()
        ..wait = (uri) async {
          if (uri.host.startsWith('slow.')) await stalled.future;
        };
      final timings = <StreamStartupTimingRecord>[];
      final request = StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: [rule('slow'), rule('fast')],
        healthStore: StreamSourceHealthStore(),
        httpClient: client,
        episode: LogicalEpisodeKey('series-target', 's01e01'),
        work: const StreamEpisodeQuery(aliases: ['Example'], seasonNumber: 1, episodeNumber: 1),
        leaseFactory: (grant, {required transport, required addressPolicy, required cancellation}) async =>
            StreamPlayIssuedLease(uri: Uri.parse(url), release: () async {}),
        onStartupTiming: timings.add,
        open: (handoff) async {
          await backend.open(handoff.request);
          await handoff.release();
          return true;
        },
      );
      final watch = Stopwatch()..start();
      final result = await openStreamPlayRequest(request);
      watch.stop();
      stalled.complete();
      debugPrint('S1 loopback openMs=${watch.elapsedMilliseconds} stages=$timings');
      expect(result.opened, isTrue);
      expect(client.tokens.first.isCancelled, isTrue);
      expect(timings.where((r) => r.succeeded), hasLength(1));
      final online = await read();
      await backend.open(local);
      final after = await read();
      debugPrint('local=$before HTTP=$online restored=$after');
      expect(after, before);
      expect(online['cache'], 'yes');
      expect(num.tryParse(online['demuxer-readahead-secs']!), 25);
      expect(num.tryParse(online['network-timeout']!), 15);
      expect(num.tryParse(online['demuxer-max-bytes']!), 134217728);
    });
  }

  testWidgets('second starts at 1200ms, late losing lease is released exactly once', (tester) async {
    final s = Scenario();
    final pending = Completer<void>();
    s.wait = (uri) async {
      if (uri.host.startsWith('one.')) await pending.future;
    };
    final future = openStreamPlayRequest(s.request([rule('one'), rule('two'), rule('three')]));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1199));
    expect(s.client.requests.map((u) => u.host).toSet(), {'one.example.test'});
    await tester.pump(const Duration(milliseconds: 1));
    expect(s.handoffs, hasLength(1));
    expect(s.tokens.first.isCancelled, isTrue);
    expect(s.grants.last.host, 'two.example.test');
    pending.complete();
    await tester.pump();
    expect(s.released, ['one.example.test']);
    expect((await future).openedSource!.key, s.handoffs.single.source.key);
    await s.handoffs.single.release();
    expect(s.released, hasLength(2));
  });
  testWidgets('WebView vs static races immediately and cancels the sniff', (tester) async {
    final s = Scenario()..sniffer = Sniffer();
    final gate = Completer<void>();
    s.client.page = (u) => u.host.startsWith('one.') ? '<html></html>' : '<video src="/v.mp4"></video>';
    s.client.wait = (u) async {
      if (u.host.startsWith('two.')) await gate.future;
    };
    final future = openStreamPlayRequest(s.request([rule('one', web: true), rule('two')]));
    await tester.pump();
    expect(s.sniffer!.started, hasLength(1));
    gate.complete();
    await tester.pump();
    expect(s.sniffer!.cancelled, s.sniffer!.started);
    expect(s.handoffs, hasLength(1));
    expect((await future).outcome, StreamOpenOutcome.opened);
    await s.handoffs.single.release();
  });
  test('static encoded player_data precedes sniff and preserves signed query', () async {
    final s = Scenario()..sniffer = Sniffer();
    const raw = 'https://media.example.test/e.m3u8?x=a%2Fb&y=2';
    final encoded = base64.encode(utf8.encode(Uri.encodeComponent(raw)));
    s.client.page = (_) => '<script>var player_data={"encrypt":"2","url":"$encoded"};</script>';
    s.sniffer!.pending.complete(const WebViewSniffResult.error(errorCode: 'no_media'));
    await openStreamPlayRequest(s.request([rule('one')]));
    expect(s.sniffer!.started, isEmpty);
    expect(s.grants.single.toString(), raw);
    await s.handoffs.single.release();
  });

  testWidgets('secondary can beat a blocked first search without waiting for query timeout', (tester) async {
    final s = Scenario();
    final late = Completer<void>();
    s.client.wait = (u) async {
      if (u.host.startsWith('one.')) await late.future;
    };
    final future = openStreamPlayRequest(s.request([rule('one'), rule('two'), rule('three')]));
    await tester.pump(const Duration(milliseconds: 2500));
    expect(s.client.tokens.first.isCancelled, isTrue);
    expect(s.grants.single.host, 'two.example.test');
    expect(s.handoffs, hasLength(1));
    late.complete();
    await tester.pump();
    expect(s.timings, hasLength(2));
    expect(s.timings.where((r) => r.failureCode == 'cancelled'), hasLength(1));
    expect((await future).opened, isTrue);
    await s.handoffs.single.release();
  });

  testWidgets('cancelling the race closes both pending attempts and late leases', (tester) async {
    final s = Scenario();
    final gate = Completer<void>();
    s.wait = (_) => gate.future;
    final future = openStreamPlayRequest(s.request([rule('one'), rule('two'), rule('three')]));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 2500));
    expect(s.tokens, hasLength(2));
    s.lifecycle.cancel();
    await tester.pump();
    expect(s.tokens.every((t) => t.isCancelled), isTrue);
    gate.complete();
    await tester.pump();
    expect(s.released, unorderedEquals(['one.example.test', 'two.example.test']));
    expect(s.handoffs, isEmpty);
    expect((await future).outcome, StreamOpenOutcome.cancelled);
  });

  testWidgets('two dynamic rules have only one WebView in flight', (tester) async {
    final s = Scenario()..sniffer = Sniffer();
    s.client.page = (_) => '<html></html>';
    final future = openStreamPlayRequest(s.request([rule('one', web: true), rule('two', web: true)]));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 2500));
    expect(s.sniffer!.started, hasLength(1));
    s.lifecycle.cancel();
    await tester.pump();
    expect(s.sniffer!.cancelled, s.sniffer!.started);
    expect((await future).outcome, StreamOpenOutcome.cancelled);
  });

  test('two failures release their slots and allow third source without a second player', () async {
    final s = Scenario();
    s.client.page = (uri) => uri.host.startsWith('three.') ? '<video src="/three.mp4"></video>' : '<html></html>';
    final rules = [rule('one'), rule('two'), rule('three')];
    final res = await openStreamPlayRequest(s.request(rules));
    expect(res.opened, isTrue);
    expect(s.grants.single.host, 'three.example.test');
    expect(s.timings.where((r) => !r.succeeded), hasLength(2));
    for (final r in rules.take(2)) {
      expect(s.health.read(r.document.id).consecutiveFailures, 1);
    }
    await s.handoffs.single.release();
  });

  test('80 percent is inclusive and requires actual playback with a known duration', () {
    bool reached(int ms, {PlaybackStatus status = PlaybackStatus.playing, int duration = 1000}) =>
        PlaybackEventCoordinator.reachedPrefetchPoint(
          PlaybackState(
            status: status,
            position: Duration(milliseconds: ms),
            duration: Duration(milliseconds: duration),
          ),
        );
    expect(reached(799), isFalse);
    expect(reached(800), isTrue);
    expect(reached(801, status: PlaybackStatus.paused), isFalse);
    expect(reached(900, duration: 0), isFalse);
  });
  test('Q10 24 minute playback renews the grant without repeating the directory', () async {
    final pre = StreamNextEpisodePrefetcher();
    addTearDown(pre.dispose);
    final s = Scenario()..prefetcher = pre;
    final rules = [rule('renew')];
    expect((await openStreamPlayRequest(s.request(rules))).opened, isTrue);
    s.client.requests.clear();
    await pre.prefetch(refresh: false);
    final warm = s.client.requests.length;
    expect(warm, greaterThan(0));
    expect(s.client.requests.any((url) => url.path == '/play/2'), isFalse);
    s.now = s.now.add(const Duration(seconds: 173));
    for (var second = 1325; second < 1440; second += 5) {
      await pre.prefetch();
      s.now = s.now.add(const Duration(seconds: 5));
    }
    final refreshes = s.client.requests.skip(warm);
    expect(refreshes.length, inInclusiveRange(4, 5));
    expect(refreshes.every((r) => r.path == '/play/2'), isTrue);
    s.client.requests.clear();
    expect((await openStreamPlayRequest(s.request(rules, episode: 2))).opened, isTrue);
    expect(s.client.requests, isEmpty);
    expect(s.timings.last.preloadedHit, isTrue);
    for (final handoff in s.handoffs) {
      await handoff.release();
    }
  });

  test('single flight prefetch never sniffs, one-shot consumption then normal WebView reopen', () async {
    final pre = StreamNextEpisodePrefetcher();
    addTearDown(pre.dispose);
    final s = Scenario()
      ..prefetcher = pre
      ..sniffer = Sniffer();
    s.sniffer!.pending.complete(const WebViewSniffResult.found(
      mediaUrl: 'https://fav.example.test/video.mp4',
      mediaKind: StreamMediaKind.mp4,
    ));
    final rules = [rule('fav', web: true)];
    expect((await openStreamPlayRequest(s.request(rules))).opened, isTrue);
    await Future.wait([pre.prefetch(), pre.prefetch()]);
    await pre.prefetch();
    expect(s.client.requests.where((u) => u.path == '/play/2'), hasLength(1));
    expect(s.grants, hasLength(1));
    expect(s.sniffer!.started, hasLength(1));
    s.client.requests.clear();
    expect((await openStreamPlayRequest(s.request(rules, episode: 2))).opened, isTrue);
    expect(s.client.requests, isEmpty);
    expect(s.timings.last.preloadedHit, isTrue);
    expect(s.sniffer!.started, hasLength(1));
    expect(s.grants, hasLength(2));
    expect((await openStreamPlayRequest(s.request(rules, episode: 2))).opened, isTrue);
    expect(s.sniffer!.started, hasLength(2));
    for (final handoff in s.handoffs) {
      await handoff.release();
    }
  });
  for (final mode in ['low', 'expired', 'cancel', 'switch', 'toggle', 'dynamic']) {
    test('prefetch guard $mode', () async {
      final pref = ValueNotifier(AppRuntimePreferences(lowMemoryMode: mode == 'low'));
      final pre = StreamNextEpisodePrefetcher(preferences: pref);
      addTearDown(pre.dispose);
      final s = Scenario()
        ..prefetcher = pre
        ..sniffer = Sniffer();
      final rules = [rule('fav')];
      await openStreamPlayRequest(s.request(rules));
      s.client.requests.clear();
      if (mode == 'toggle' || mode == 'switch' || mode == 'cancel') {
        final gate = Completer<void>();
        s.client.wait = (_) => gate.future;
        final pending = pre.prefetch();
        final token = s.client.tokens.last;
        if (mode == 'toggle') {
          pref.value = const AppRuntimePreferences(lowMemoryMode: true);
        } else if (mode == 'switch') {
          s.client.wait = null;
          await openStreamPlayRequest(s.request(rules));
        } else {
          pre.cancel();
        }
        await Future<void>.delayed(Duration.zero);
        expect(token.isCancelled, isTrue);
        gate.complete();
        await pending;
        s.client.wait = null;
      } else {
        if (mode == 'dynamic') s.client.page = (_) => '<html></html>';
        await pre.prefetch();
        expect(s.sniffer!.started, isEmpty);
        if (mode == 'low') expect(s.client.requests, isEmpty);
        if (mode == 'expired') s.now = s.now.add(const Duration(seconds: 30));
      }
      s.client.requests.clear();
      s.client.page = (_) => '<video src="/new.mp4"></video>';
      expect((await openStreamPlayRequest(s.request(rules, episode: 2))).opened, isTrue);
      expect(s.client.requests, isNotEmpty);
      expect(s.grants.last.path, '/new.mp4');
      for (final handoff in s.handoffs) {
        await handoff.release();
      }
    });
  }
  test('only HTTP(S) paths use file-local network tuning', () {
    for (final local in [
      null,
      '',
      'movie.mkv',
      'file:///home/movie.mp4',
      r'C:\folder\https.mp4',
      'smb://server/a',
      'http:bad',
    ]) {
      expect(LibmpvPlanBPlayerBackend.networkOptions(local), isEmpty);
    }
    for (final remote in ['http://127.0.0.1/lease', 'HTTPS://media.example.test/a']) {
      expect(LibmpvPlanBPlayerBackend.networkOptions(remote), {
        'file-local-options/cache': 'yes',
        'file-local-options/demuxer-max-bytes': '134217728',
        'file-local-options/demuxer-readahead-secs': '25',
        'file-local-options/network-timeout': '15',
      });
    }
  });
  test('manual lock overrides prior health and does not start another source', () async {
    final a = rule('a'), b = rule('b');
    final s = Scenario()..manual = b.document.id;
    s.health.record(a.document.id, succeeded: true, elapsedMs: 10);
    await openStreamPlayRequest(s.request([a, b]));
    expect(s.client.requests.map((u) => u.host).toSet(), {'b.example.test'});
    await s.handoffs.single.release();
  });
  test('automatic source prefers healthy fast rule and issues no speculative request before deadline', () async {
    final a = rule('a'), b = rule('b');
    final s = Scenario();
    s.health.record(b.document.id, succeeded: true, elapsedMs: 10);
    await openStreamPlayRequest(s.request([a, b]));
    expect(s.client.requests.map((u) => u.host).toSet(), {'b.example.test'});
    expect(s.health.read(b.document.id).attempts, 2);
    await s.handoffs.single.release();
  });
  test('HTML5, inline JSON, percent encoding and safety rejection', () {
    Uri? extract(String body) => const StreamRuleAdapter().directMediaUri(
      StreamRuleTransportResponse(
        statusCode: 200,
        bodyText: body,
        finalUri: Uri.parse('https://media.example.test/detail/'),
      ),
    );
    for (final body in [
      '<video><source src="a.mp4"></video>',
      '<video src="a.mp4"></video>',
      '<script>player_aaaa={"url":"a%2Emp4","encrypt":1};</script>',
      '<script type="application/json">{"data":{"sources":[{"url":"a.mp4"}]}}</script>',
      '{"url":"a.mp4"}',
    ]) {
      expect(extract(body)?.path, '/detail/a.mp4');
    }
    for (final body in [
      '<script>config={"url":"http://localhost/a.mp4"}</script>',
      '{"url":"javascript:bad.mp4"}',
      '{"url":"https://user@media.example.test/a.mp4"}',
      '{"url":"https://127.0.0.1/a.mp4"}',
      '{"url":"a.mp4","encrypt":7}',
      '{"url":"%.mp4","encrypt":1}',
      '{"url":"a.mp4","encrypt":2}',
      '<!-- <video src="a.mp4"></video> -->',
      'captcha<video src="a.mp4"></video>',
    ]) {
      expect(extract(body), isNull, reason: body);
    }
  });

  test('external feedback, cancellation and unload barrier callbacks are wired', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'P1 Callback Rule'));
    final pending = Completer<StreamRuleHttpResult>();
    final client = FakeRuleHttpClient((request) => pending.future);
    final lifecycle = StreamOpenLifecycle();
    final feedback = <StreamOpenFeedback>[];
    final cancelled = <SourceItemRef>[];
    final barriers = <SourceItemRef>[];
    var openCalls = 0;
    final future = openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: lifecycle,
        rules: <CompiledStreamRule>[rule],
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: client,
        leaseFactory: FakeLeaseFactory().open,
        budgetConfig: const StreamOpenBudgetConfig(
          feedbackDelay: Duration(milliseconds: 20),
          queryTimeout: Duration(seconds: 5),
          totalTimeout: Duration(seconds: 5),
        ),
        onFeedback: feedback.add,
        onCancel: cancelled.add,
        awaitUnloadBarrier: (candidate) async {
          barriers.add(candidate);
        },
        open: (handoff) async {
          openCalls += 1;
          return true;
        },
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(feedback, isNotEmpty);
    expect(feedback.first.phase, StreamOpenFeedbackPhase.querying);
    lifecycle.cancel();
    final result = await future;
    expect(result.outcome, StreamOpenOutcome.cancelled);
    expect(cancelled, hasLength(1));
    expect(barriers, hasLength(1));
    expect(cancelled.single.key, barriers.single.key);
    expect(openCalls, 0);
  });

  test('non-webview rule falls back to WebView DOM when search and chapter return 403/503', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'WebView Blocked Fallback'));
    final client = FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/search') {
        return const StreamRuleHttpResult.failure(StreamFetchStatus.httpError, statusCode: 403);
      }
      if (request.uri.path == '/r1/work/1') {
        return const StreamRuleHttpResult.failure(StreamFetchStatus.httpError, statusCode: 503);
      }
      return fixtureOk('<video src="/media/dom.m3u8"></video>');
    });
    final sniffer = _HttpPageSniffer((request) {
      if (request.url.path == '/r1/search') {
        return fixtureSearchBody('Target Work 第二季', '/r1/work/1');
      }
      if (request.url.path == '/r1/work/1') {
        return fixtureChapterBody();
      }
      return '';
    });
    final leases = FakeLeaseFactory();
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: client,
        webViewSniffer: sniffer,
        leaseFactory: leases.open,
        open: (_) async => true,
      ),
    );
    expect(result.outcome, StreamOpenOutcome.opened);
    final paths = sniffer.pageRequests.map((request) => request.url.path).toList();
    expect(paths, contains('/r1/search'));
    expect(paths, contains('/r1/work/1'));
  });

  test('requiresWebview rule retries hidden WebView sniff when first lease fails', () async {
    final rule = fixtureCompile(
      fixtureRulePayload(name: 'WebView Lease Fallback', extra: const <String, Object?>{'useWebview': true}),
    );
    final client = FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/search') {
        return fixtureOk(fixtureSearchBody('Target Work S2', '/r1/work/1'));
      }
      if (request.uri.path == '/r1/work/1') {
        return fixtureOk(fixtureChapterBody());
      }
      return fixtureOk('<video src="/media/static-fail.m3u8"></video>');
    });
    final sniffer = LeaseFallbackSniffer();
    final grants = <StreamMediaLeaseGrant>[];
    final leases = <Completer<void>>[];
    var attempts = 0;
    final handoffs = <StreamPlayOpenHandoff>[];
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: client,
        webViewSniffer: sniffer,
        leaseFactory: (grant, {required transport, required addressPolicy, required cancellation}) async {
          attempts += 1;
          grants.add(grant);
          if (attempts == 1) {
            throw StateError('first candidate rejected');
          }
          final released = Completer<void>();
          leases.add(released);
          return StreamPlayIssuedLease(
            uri: Uri.parse('http://127.0.0.1:4300/session/media.m3u8'),
            release: () async {
              if (!released.isCompleted) released.complete();
            },
          );
        },
        open: (handoff) async {
          handoffs.add(handoff);
          return true;
        },
      ),
    );

    expect(
      result.outcome,
      StreamOpenOutcome.opened,
      reason: 'business=${result.businessFailures} shard=${result.shardFailures}',
    );
    expect(attempts, 2);
    expect(client.requests.where((r) => r.stage == StreamRuleStageKind.play), isEmpty);
    expect(grants.first.mediaUri.toString(), 'https://media.cdn.test/v/rejected.m3u8');
    expect(grants.last.mediaUri.toString(), 'https://media.cdn.test/v/from-webview.m3u8');
    expect(sniffer.requests, hasLength(2));
    expect(sniffer.requests.last.excludedUrls, contains(grants.first.mediaUri.toString()));
    expect(sniffer.requests.every((request) => request.url.path == '/r1/play/1'), isTrue);
    expect(handoffs, hasLength(1));
    await handoffs.single.release();
  });

  test('requiresWebview rule falls back to WebView DOM when search returns empty SPA page', () async {
    final rule = fixtureCompile(
      fixtureRulePayload(name: 'WebView Search DOM', extra: const <String, Object?>{'useWebview': true}),
    );
    final client = FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/search') {
        return fixtureOk('<html><body><div id="app"></div></body></html>');
      }
      if (request.uri.path == '/r1/work/1') {
        return fixtureOk(fixtureChapterBody());
      }
      return fixtureOk('<video src="/media/dom.m3u8"></video>');
    });
    final sniffer = _HttpPageSniffer(
      (request) => request.url.path == '/r1/search' ? fixtureSearchBody('Target Work 第二季', '/r1/work/1') : '',
    );
    final leases = FakeLeaseFactory();
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: client,
        webViewSniffer: sniffer,
        leaseFactory: leases.open,
        open: (_) async => true,
      ),
    );
    expect(result.outcome, StreamOpenOutcome.opened);
    expect(sniffer.pageRequests, isNotEmpty);
    expect(sniffer.pageRequests.every((request) => request.url.path == '/r1/search'), isTrue);
  });

  test('requiresWebview rule falls back to WebView DOM when chapter page is empty SPA', () async {
    final rule = fixtureCompile(
      fixtureRulePayload(name: 'WebView Chapter DOM', extra: const <String, Object?>{'useWebview': true}),
    );
    final client = FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/search') {
        return fixtureOk(fixtureSearchBody('Target Work 第二季', '/r1/work/1'));
      }
      if (request.uri.path == '/r1/work/1') {
        return fixtureOk('<html><body><div id="app"></div></body></html>');
      }
      return fixtureOk('<video src="/media/dom.m3u8"></video>');
    });
    final sniffer = _HttpPageSniffer((request) => request.url.path == '/r1/work/1' ? fixtureChapterBody() : '');
    final leases = FakeLeaseFactory();
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: client,
        webViewSniffer: sniffer,
        leaseFactory: leases.open,
        open: (_) async => true,
      ),
    );
    expect(result.outcome, StreamOpenOutcome.opened);
    expect(sniffer.pageRequests, isNotEmpty);
    expect(sniffer.pageRequests.every((request) => request.url.path == '/r1/work/1'), isTrue);
  });

  test('propagates detailed stream lease failure hint', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'Lease Hint Rule'));
    final client = FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/search') {
        return fixtureOk(fixtureSearchBody('Target Work 第二季', '/r1/work/1'));
      }
      if (request.uri.path == '/r1/work/1') {
        return fixtureOk(fixtureChapterBody());
      }
      return fixtureOk('<video src="/media/hint.m3u8"></video>');
    });
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: client,
        leaseFactory: (grant, {required transport, required addressPolicy, required cancellation}) async {
          throw const StreamMediaLeaseException(StreamMediaLeaseError.upstreamFailed, detailCode: 'http:403');
        },
        open: (_) async => true,
      ),
    );
    expect(result.outcome, StreamOpenOutcome.failed);
    expect(result.failureHint, '拉流 403 防盗链拒绝');
  });

  test('propagates site_blocked WebView failure hint', () async {
    final rule = fixtureCompile(
      fixtureRulePayload(name: 'Site Blocked Rule', extra: const <String, Object?>{'useWebview': true}),
    );
    final client = FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/search') {
        return fixtureOk(fixtureSearchBody('Target Work 第二季', '/r1/work/1'));
      }
      if (request.uri.path == '/r1/work/1') {
        return fixtureOk(fixtureChapterBody());
      }
      return fixtureOk('<html><body>no static media</body></html>');
    });
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: client,
        webViewSniffer: SiteBlockedSniffer(),
        leaseFactory: FakeLeaseFactory().open,
        open: (_) async => true,
      ),
    );
    expect(result.outcome, StreamOpenOutcome.failed);
    expect(result.failureHint, '站点拦截（403/503），请切换节点或换源');
  });

  test('probe honors httpRequestTimeout over budget query timeout', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'Probe Timeout Rule'));
    final client = FakeRuleHttpClient((request) async {
      await Future<void>.delayed(const Duration(milliseconds: 120));
      if (request.uri.path == '/r1/search') {
        return fixtureOk(fixtureSearchBody('Target Work 第二季', '/r1/work/1'));
      }
      if (request.uri.path == '/r1/work/1') {
        return fixtureOk(fixtureChapterBody());
      }
      return fixtureOk('<video src="/media/timeout.m3u8"></video>');
    });
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: client,
        budgetConfig: const StreamOpenBudgetConfig(
          queryTimeout: Duration(seconds: 2),
          resolveTimeout: Duration(seconds: 2),
          outputTimeout: Duration(seconds: 2),
          totalTimeout: Duration(seconds: 5),
          feedbackDelay: Duration(milliseconds: 10),
        ),
        httpRequestTimeout: const Duration(milliseconds: 30),
        leaseFactory: FakeLeaseFactory().open,
        open: (_) async => true,
      ),
    );
    expect(result.outcome, StreamOpenOutcome.failed);
    expect(result.shardFailures, {StreamOpenShardFailure.probeTimeout});
  });

  test('caps WebView page captures to at most 1 across multiple aliases when 403/empty', () async {
    final rule = fixtureCompile(
      fixtureRulePayload(name: 'Multi Alias Guard Rule', extra: const <String, Object?>{'useWebview': true}),
    );
    final client = FakeRuleHttpClient((request) async {
      return StreamRuleHttpResult.success(
        StreamRuleTransportResponse(statusCode: 403, bodyText: '<html>blocked</html>', finalUri: request.uri),
      );
    });
    final sniffer = _HttpPageSniffer((_) => '<html><body>empty spa</body></html>');
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: const StreamEpisodeQuery(
          aliases: <String>['Alias One', 'Alias Two', 'Alias Three', 'Alias Four', 'Alias Five'],
          seasonNumber: 2,
          kind: StreamEpisodeKind.episode,
          episodeNumber: 1,
        ),
        episode: fixtureEpisode,
        httpClient: client,
        webViewSniffer: sniffer,
        leaseFactory: FakeLeaseFactory().open,
        open: (_) async => true,
      ),
    );
    expect(result.outcome, StreamOpenOutcome.failed);
    expect(sniffer.pageRequests, hasLength(1));
  });

  test('emits 4-stage startup timing record and precise Chinese failure hints without leaking Cookie', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'Alpha'));
    final client = FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/work/preloaded') {
        return fixtureOk('<div class="road"><a href="/r1/play/ep1">第01集</a></div>');
      }
      if (request.uri.path == '/r1/play/ep1') {
        return fixtureOk('<video src="/media/ep1.m3u8"></video>');
      }
      return fixtureOk('<html>unexpected</html>');
    });

    final successTimings = <StreamStartupTimingRecord>[];
    final leases = FakeLeaseFactory();
    final opened = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: fixtureWork(season: 2, episode: 1),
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
        leaseFactory: leases.open,
        onStartupTiming: successTimings.add,
        open: (_) async => true,
      ),
    );
    expect(opened.outcome, StreamOpenOutcome.opened);
    expect(successTimings, hasLength(1));
    expect(successTimings.single.preloadedHit, isTrue);
    expect(successTimings.single.ruleId, rule.document.id);
    expect(successTimings.single.chapterMs, greaterThanOrEqualTo(0));
    expect(successTimings.single.leaseMs, greaterThanOrEqualTo(0));
    expect(successTimings.single.totalMs, greaterThanOrEqualTo(0));
    expect(successTimings.single.failureCode, isNull);

    final failTimings = <StreamStartupTimingRecord>[];
    final failed403 = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: fixtureWork(season: 2, episode: 1),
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
        onStartupTiming: failTimings.add,
        leaseFactory: (grant, {required transport, required addressPolicy, required cancellation}) async {
          throw const StreamMediaLeaseException(StreamMediaLeaseError.upstreamFailed, detailCode: 'http:403');
        },
        open: (_) async => true,
      ),
    );
    expect(failed403.outcome, StreamOpenOutcome.failed);
    expect(failed403.failureHint, contains('403'));
    expect(failed403.failureHint, contains('防盗链'));
    expect(failTimings, hasLength(1));
    expect(failTimings.single.failureCode, 'hls:http:403');
  });

  test('challenge_window_closed reports dedicated hint instead of 403/503', () async {
    final rule = fixtureCompile(
      fixtureRulePayload(name: 'Challenge Closed Rule', extra: const <String, Object?>{'useWebview': true}),
    );
    final client = FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/search') {
        return fixtureOk(fixtureSearchBody('Target Work 第二季', '/r1/work/1'));
      }
      if (request.uri.path == '/r1/work/1') {
        return fixtureOk(fixtureChapterBody());
      }
      return fixtureOk('<html><body>empty</body></html>');
    });
    final closedSniffer = ChallengeClosedSniffer();
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: client,
        webViewSniffer: closedSniffer,
        leaseFactory: FakeLeaseFactory().open,
        open: (_) async => true,
      ),
    );
    expect(result.outcome, StreamOpenOutcome.failed);
    expect(result.failureHint, '人机验证未完成，请重试');
    expect(result.failureHint, isNot(contains('403')));
  });

  test(
    'probe falls back to WebView capturePage on GET 429/networkError but skips fallback on POST or timeout',
    () async {
      final getRule = fixtureCompile(fixtureRulePayload(name: 'Get Fallback Rule'));
      final sniffer = _HttpPageSniffer((request) => request.url.path == '/r1/search'
          ? fixtureSearchBody('Target Work 第二季', '/r1/work/1')
          : fixtureChapterBody());

      final client429 = FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return const StreamRuleHttpResult.failure(StreamFetchStatus.httpError, statusCode: 429);
        }
        if (request.uri.path == '/r1/work/1') {
          return fixtureOk(fixtureChapterBody());
        }
        return fixtureOk('<video src="/media/ok.m3u8"></video>');
      });
      final res429 = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[getRule],
          work: fixtureWork(),
          episode: fixtureEpisode,
          httpClient: client429,
          webViewSniffer: sniffer,
          leaseFactory: FakeLeaseFactory().open,
          open: (_) async => true,
        ),
      );
      expect(res429.outcome, StreamOpenOutcome.opened);
      expect(sniffer.pageRequests, hasLength(1));

      final clientNetErr = FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return const StreamRuleHttpResult.failure(StreamFetchStatus.tlsError);
        }
        if (request.uri.path == '/r1/work/1') {
          return fixtureOk(fixtureChapterBody());
        }
        return fixtureOk('<video src="/media/ok.m3u8"></video>');
      });
      final resNetErr = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[getRule],
          work: fixtureWork(),
          episode: fixtureEpisode,
          httpClient: clientNetErr,
          webViewSniffer: sniffer,
          leaseFactory: FakeLeaseFactory().open,
          open: (_) async => true,
        ),
      );
      expect(resNetErr.outcome, StreamOpenOutcome.opened);
      expect(clientNetErr.requests.map((r) => r.uri.path), ['/r1/search']);
      expect(sniffer.pageRequests.map((r) => r.url.path), ['/r1/search', '/r1/search', '/r1/work/1', '/r1/play/1']);

      final postRule = fixtureCompile(
        fixtureRulePayload(name: 'Post No Fallback Rule', extra: const <String, Object?>{'usePost': true}),
      );
      final postClient = FakeRuleHttpClient((request) async {
        return const StreamRuleHttpResult.failure(StreamFetchStatus.unreachable);
      });
      final resPost = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[postRule],
          work: fixtureWork(),
          episode: fixtureEpisode,
          httpClient: postClient,
          webViewSniffer: sniffer,
          leaseFactory: FakeLeaseFactory().open,
          open: (_) async => true,
        ),
      );
      expect(resPost.outcome, StreamOpenOutcome.failed);
      expect(sniffer.pageRequests, hasLength(4));
    },
  );
}
