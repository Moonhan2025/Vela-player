import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/app/stream_directory_discovery.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play/probe_coordinator.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_cdn_header_policy_cache.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_media_lease.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_episode_match.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/webview_media_sniffer.dart';

import 'stream_f1_v112_test.dart' show respond, source;
import 'stream_play_request_test.dart' hide main;
import 'stream_session_binding_test.dart' show streamFixtures;
import 'stream_startup_speedup_s1_test.dart' show Sniffer;

class _Browser extends Sniffer {
  late WebViewSniffRequest observed;

  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest request) async {
    if (request.url.host == 'web.example.invalid') observed = request;
    return const WebViewSniffResult.found(
      mediaUrl: 'https://web.example.invalid/video.mp4',
      mediaKind: StreamMediaKind.mp4,
    );
  }
}

void main() {
  test('API race, fallback tier and sticky cached directory retain original ordinal', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final origins = <bool>[];
    server.listen((request) async {
      final hasOrigin = request.headers.value('origin') != null;
      origins.add(hasOrigin);
      if (hasOrigin) {
        request.response.statusCode = 403;
      } else {
        request.response.write('''#EXTM3U
#EXT-X-TARGETDURATION:1
#EXTINF:1.0,
seg.ts
#EXT-X-ENDLIST
''');
      }
      await request.response.close();
    });
    StreamCdnHeaderPolicyCache.shared.clear();
    addTearDown(StreamCdnHeaderPolicyCache.shared.clear);
    final loopback = StreamTransport(
      allowedHosts: const {'127.0.0.1'},
      addressPolicy: const StreamAddressPolicy.isolatedLoopbackForTesting(allowInsecureHttp: true),
      minimumRequestInterval: Duration.zero,
    );
    addTearDown(loopback.close);
    final client = FakeRuleHttpClient((r) async {
      if (r.uri.host == 'slow.example.invalid') return fixtureOk('<root/>');
      await Future<void>.delayed(const Duration(milliseconds: 4));
      if (r.stage == StreamRuleStageKind.search && r.uri.queryParameters['q'] != 'Target Work') {
        return fixtureOk('<root/>');
      }
      return respond(r);
    });
    final rules = [source('slow'), source('api', api: true)];
    final records = <StreamStartupTimingRecord>[];
    for (final cached in [false, true]) {
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: rules,
          work: const StreamEpisodeQuery(aliases: ['Target Work S2'], seasonNumber: 2, episodeNumber: 1),
          episode: fixtureEpisode,
          httpClient: client,
          onStartupTiming: records.add,
          leaseFactory: (grant, {required transport, required addressPolicy, required cancellation}) async {
            final lease = await StreamMediaLease.start(
              transport: loopback,
              sourceUri: Uri.parse('http://127.0.0.1:${server.port}/media.m3u8'),
              headers: const {'Origin': 'https://example.invalid'},
              cancellation: cancellation,
              prefetchInitialSegments: false,
            );
            return StreamPlayIssuedLease(
              uri: lease.manifestUri,
              release: lease.release,
              headerCacheHit: lease.headerCacheHit,
            );
          },
          open: (handoff) async {
            handoff.onBackendOpen!();
            await Future<void>.delayed(const Duration(milliseconds: 4));
            handoff.onFirstFrame!();
            await handoff.release();
            return true;
          },
        ),
      );
      expect(result.opened, isTrue, reason: records.toString());
      final record = records.lastWhere((r) => r.succeeded);
      expect(record.fastPathKind, 'httpApi');
      expect(record.raceWinnerIndex, 1);
      expect(record.queryFallbackTier, 1);
      // An empty first query must go back to the network even when the
      // successful alias and chapter are cached.
      expect(record.catalogCacheHit, isFalse);
      expect(record.leaseHeaderCacheHit, cached);
      expect(record.searchMs, greaterThan(0));
      expect(record.chapterMs, cached ? 0 : greaterThan(0));
      expect(record.sniffMs, greaterThan(0));
      expect(record.leaseMs, greaterThan(0));
      expect(record.firstFrameMs, greaterThan(0));
      expect(record.totalMs, greaterThanOrEqualTo(record.firstFrameMs));
    }
    expect(origins, [true, false, false]);
    expect(client.requests.where((r) => r.uri.path == '/work' && r.uri.host == 'api.example.invalid'), hasLength(1));
  });

  test('Top four preheat shares both directory stages with foreground', () async {
    final rules = [source('warm'), source('backup'), source('third')];
    final client = FakeRuleHttpClient(respond);
    final preheat = StreamCatalogPreheat();
    addTearDown(preheat.cancel);
    preheat.schedule(
      () async =>
          StreamEpisodeProbeInput(rules: rules, work: fixtureWork(), episode: fixtureEpisode, httpClient: client),
    );
    await streamFixtures.wait(() => client.requests.length >= 6);
    expect(client.requests, hasLength(6));
    final records = <StreamStartupTimingRecord>[];
    final future = openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: rules,
        manualRuleId: rules.first.document.id,
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: client,
        leaseFactory: FakeLeaseFactory().open,
        onStartupTiming: records.add,
        open: (handoff) async {
          await handoff.release();
          return true;
        },
      ),
    );
    expect((await future).opened, isTrue);
    expect(client.requests, hasLength(7));
    expect(client.requests.last.stage, StreamRuleStageKind.play);
    final record = records.single;
    expect(record.catalogCacheHit, isTrue);
    expect(record.queryFallbackTier, 0);
    expect(record.searchMs, 0);
    expect(record.chapterMs, 0);
  });

  for (final race in [false, true]) {
    test('WebView channel flags with race=$race', () async {
      final browser = _Browser();
      final records = <StreamStartupTimingRecord>[];
      final web = fixtureCompile(
        fixtureRulePayload(
          name: 'web',
          baseUrl: 'https://web.example.invalid',
          extra: {'useWebview': true, 'useLegacyParser': true, 'adBlocker': false},
        ),
      );
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: [web, if (race) source('other', web: true)],
          work: fixtureWork(),
          episode: fixtureEpisode,
          httpClient: FakeRuleHttpClient(
            (r) => r.stage == StreamRuleStageKind.play ? fixtureOk('<html/>') : respond(r),
          ),
          webViewSniffer: browser,
          onStartupTiming: records.add,
          leaseFactory: FakeLeaseFactory().open,
          open: (h) async {
            await h.release();
            return true;
          },
        ),
      );
      expect(result.opened, isTrue, reason: records.toString());
      final args = browser.observed.toChannelArguments();
      expect(args['fastStart'], race);
      expect(args['useLegacyParser'], isTrue);
      expect(args['adBlocker'], isFalse);
      final winner = records.singleWhere((r) => r.succeeded);
      expect(winner.fastPathKind, race ? 'webViewFast' : 'none');
      expect(winner.firstFrameMs, -1);
    });
  }

  test('generation fence, preheat cancellation and immutable 20-entry FIFO', () async {
    final f = streamFixtures;
    final h = await f.start();
    addTearDown(h.close);
    final session = h.controller.streamPlaybackSession;
    final binding = session.streamSessionBinding;
    final intent = f.intent(
      rules: [f.rule(name: 'Cookie Bearer password', host: 'alpha')],
    );
    final first = h.controller.openStreamPlay(intent);
    await f.wait(() => h.backend.openRequests.isNotEmpty);
    final old = session.generation;
    var read = false;
    final warm = StreamCatalogPreheat();
    warm.schedule(() async {
      read = true;
      return null;
    }, workId: intent.workId);
    h.controller.cancelPendingStreamPlay();
    expect((await first).opened, isFalse);
    final second = h.controller.openStreamPlay(intent);
    await f.wait(() => h.backend.openRequests.length == 2);
    await binding.onVerifiedOutput(old);
    await Future<void>.delayed(const Duration(milliseconds: 160));
    expect(read, isFalse);
    expect(binding.recentStartupDiagnostics.where((r) => r.succeeded), isEmpty);
    h.backend.emitState(f.video(h.backend.openRequests.last.uri, const Duration(seconds: 1)));
    expect((await second).opened, isTrue);
    final success = binding.lastStartupTiming!;
    expect(success.firstFrameMs, greaterThanOrEqualTo(150));
    final snapshot = binding.recentStartupDiagnostics;
    expect(() => snapshot.clear(), throwsUnsupportedError);
    h.server.failSearch = true;
    for (var i = 0; i < 20; i++) {
      final rule = fixtureCompile(
        fixtureRulePayload(
          name: 'private title $i',
          baseUrl: 'https://example.invalid',
          extra: {'id': 'Cookie.Bearer.token.password.$i'},
        ),
      );
      await h.controller.openStreamPlay(f.intent(rules: [rule]));
      if (i == 18) {
        expect(binding.recentStartupDiagnostics.first, same(success));
      }
    }
    expect(snapshot.last, same(success));
    final ring = binding.recentStartupDiagnostics;
    expect(ring, hasLength(20));
    expect(ring.every((r) => !r.succeeded && r.firstFrameMs == -1 && r.raceWinnerIndex == -1), isTrue);
    expect(
      ring.toString(),
      isNot(
        matches(
          RegExp(r'cookie|bearer|token|password|https?://|[a-z]:[\\/]|private title|Target Work', caseSensitive: false),
        ),
      ),
    );
  });

  test('untrusted lease details never reach timing callback', () async {
    final records = <StreamStartupTimingRecord>[];
    await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: [source('redact')],
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: FakeRuleHttpClient(respond),
        onStartupTiming: records.add,
        leaseFactory: (g, {required transport, required addressPolicy, required cancellation}) async =>
            throw StreamMediaLeaseException(
              StreamMediaLeaseError.upstreamFailed,
              detailCode: 'http:403 Cookie Bearer token password https://example.invalid/ ${Directory.current.path}',
            ),
        open: (_) async => fail('unexpected open'),
      ),
    );
    expect(records.single.failureCode, 'unknown');
    expect(records.single.firstFrameMs, -1);
  });
}
