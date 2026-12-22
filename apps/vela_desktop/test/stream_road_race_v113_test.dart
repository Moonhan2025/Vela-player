import 'dart:async';

import 'package:vela_desktop/src/app/stream_directory_discovery.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_play/play_models.dart' show RuleCandidate;
import 'package:vela_desktop/src/media/stream_catalog_cache.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';

import 'package:vela_desktop/src/media/webview_media_sniffer.dart';

import 'stream_startup_speedup_s1_test.dart' show Sniffer;
import 'stream_f1_v112_test.dart' show respond, source;
import 'stream_play_request_test.dart' hide main;

class _Browser extends Sniffer {
  _Browser(this.code);
  final String code;
  final paths = <String>[];

  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest request) async {
    paths.add(request.url.path);
    if (request.url.path.endsWith('/1')) {
      if (code == 'stall') return super.sniff(request);
      return WebViewSniffResult.error(errorCode: code, iframeDepth: 2);
    }
    return const WebViewSniffResult.found(
      mediaUrl: 'https://roads.example.invalid/good.mp4',
      mediaKind: StreamMediaKind.mp4,
    );
  }
}

void main() {
  test('road division honors the floor, remaining time, and manual/last road', () {
    const config = StreamOpenBudgetConfig();
    Duration slice(int seconds, int count, {bool manual = false}) => config.roadBudget(
      remaining: Duration(seconds: seconds), remainingRoads: count, manual: manual,
    );
    expect(slice(18, 2), const Duration(seconds: 9));
    expect(slice(10, 3), const Duration(microseconds: 3333333));
    expect(slice(4, 3), const Duration(seconds: 2));
    expect(slice(1, 3), const Duration(seconds: 1));
    expect(slice(10, 1), const Duration(seconds: 10));
    expect(slice(10, 2, manual: true), const Duration(seconds: 10));
  });

  test('direct chapter skips page traffic, cooldown expires and manual overrides it', () async {
    final rule = source('direct', web: true);
    final browser = _Browser('timeout');
    final client = FakeRuleHttpClient((r) => r.stage == StreamRuleStageKind.chapter
        ? fixtureOk(fixtureChapterBody(firstHref: '/r1/play/2', secondHref: '/fast.mp4'))
        : respond(r));
    final catalog = StreamCatalogCache();
    final played = <String>[];
    var rejectDirect = true;
    var clock = DateTime.utc(2026);
    Future<void> play({int? manual}) async {
      final result = await openStreamPlayRequest(StreamPlayRequest(
        rules: [rule], manualRoadIndex: manual, lifecycle: StreamOpenLifecycle(),
        work: fixtureWork(), episode: fixtureEpisode, clock: () => clock,
        catalogCache: catalog, httpClient: client, webViewSniffer: browser,
        leaseFactory: (grant, {required transport, required addressPolicy, required cancellation}) async {
          played.add(grant.mediaUri.path);
          if (rejectDirect && grant.mediaUri.path == '/fast.mp4') throw StateError('rejected');
          return FakeLeaseFactory().open(grant, transport: transport, addressPolicy: addressPolicy, cancellation: cancellation);
        },
        open: (h) async {
          await h.release();
          return true;
        },
      ));
      expect(result.opened, isTrue);
    }
    await play();
    expect(played, ['/fast.mp4', '/good.mp4']);
    rejectDirect = false;
    catalog.syncRules('invalidate-sticky');
    await play();
    expect(played.last, '/good.mp4');
    clock = clock.add(const Duration(minutes: 3));
    await play();
    expect(played.last, '/good.mp4');
    catalog.syncRules('expire');
    await play();
    expect(played.last, '/fast.mp4');
    await play(manual: 0);
    expect(played.last, '/good.mp4');
    expect(client.requests.where((r) => r.stage == StreamRuleStageKind.play), isEmpty);
  });

  test('per-road median discounts outliers and isolates sessions', () async {
    final rule = source('median');
    final request = StreamPlayRequest(rules: [rule], lifecycle: StreamOpenLifecycle(),
        work: fixtureWork(), episode: fixtureEpisode, httpClient: FakeRuleHttpClient(respond), open: (_) async => false);
    final ref = SourceItemRef(endpointId: 'endpoint', providerItemId: 'item', kind: MediaSourceKind.communityExtension,
        seriesCanonicalId: 'series-target', episodeKey: 's02e01');
    final catalog = StreamCatalogCache();
    RuleCandidate binding(Object scope) {
      final b = RuleCandidate(request, rule, ref)..bindHistory(scope, 'series', null);
      addTearDown(b.session.closeOwnedOnce);
      return b;
    }
    final b = binding(catalog);
    expect(b.roadCost(1, direct: true, preferred: false), lessThan(b.roadCost(0, direct: false, preferred: false)));
    b.match = (await StreamEpisodeProbe(request, null).runProbe(b, StreamRequestCancellation())).match!;
    for (final ms in [500, 700, 15000]) {
      b
        ..openedAtMs = 10
        ..frameAtMs = 10 + ms
        ..recordPlayback();
    }
    expect(binding(catalog).roadCost(0, direct: false, preferred: false), 700);
    b.coolRoad(1);
    expect(binding(catalog).roadCost(1, direct: true, preferred: true), greaterThan(b.roadCost(0, direct: false, preferred: false)));
    expect(binding(StreamCatalogCache()).roadCost(1, direct: true, preferred: true), lessThan(0));
  });

  for (final code in ['timeout', 'stall', 'webview_iframe_failed:iframe:2']) {
    testWidgets('$code switches only the failed road and maps final identity', (tester) async {
      final browser = _Browser(code);
      final leases = FakeLeaseFactory();
      StreamPlayOpenHandoff? winner;
      int? road;
      final future = openStreamPlayRequest(StreamPlayRequest(
        rules: [source('roads', web: true), source('pending', web: true)],
        lifecycle: StreamOpenLifecycle(),
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: FakeRuleHttpClient((r) {
          if (r.uri.host.startsWith('pending')) return Completer<StreamRuleHttpResult>().future;
          return r.stage == StreamRuleStageKind.chapter ? fixtureOk(fixtureChapterBody()) : respond(r);
        }),
        webViewSniffer: browser,
        leaseFactory: leases.open,
        onWinner: (match) => road = match.chapterSelection.roadIndex,
        open: (h) async {
          winner = h;
          await h.release();
          return true;
        },
      ));
      await tester.pump();
      if (code == 'stall') await tester.pump(const Duration(milliseconds: 5100));
      final paths = [...browser.paths];
      await tester.pump(const Duration(seconds: 13));
      final result = await future;
      expect(paths, ['/r1/play/1', '/r1/play/2']);
      expect(result.opened, isTrue);
      expect(road, 1);
      expect(result.openedSource?.key, winner!.source.key);
      expect(leases.releaseCalls, 1);
      if (code == 'stall') expect(browser.cancelled, [browser.started.single]);
    });
  }

  test('manual selection never crosses roads and retains iframe depth', () async {
    final browser = _Browser('webview_iframe_failed:iframe:2');
    final rule = source('manual', web: true);
    final result = await openStreamPlayRequest(StreamPlayRequest(
      rules: [rule], manualRuleId: rule.document.id, manualRoadIndex: 0,
      lifecycle: StreamOpenLifecycle(), work: fixtureWork(), episode: fixtureEpisode,
      httpClient: FakeRuleHttpClient((r) => r.stage == StreamRuleStageKind.chapter ? fixtureOk(fixtureChapterBody()) : respond(r)),
      webViewSniffer: browser, leaseFactory: FakeLeaseFactory().open, open: (_) async => false,
    ));
    expect(browser.paths, ['/r1/play/1']);
    expect(result.failureHint, contains('播放器嵌套页连接失败'));
    expect(result.failureHint, contains('2'));
  });
}
