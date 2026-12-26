import 'dart:async';

import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/media/remote/auth/safe_redirect_guard.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/webview_media_sniffer.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_diagnostic.dart';

import '../../stream_startup_speedup_s1_test.dart'
    show Client, Scenario, Sniffer, rule;

class _RecordingSniffer extends Sniffer {
  final requests = <WebViewSniffRequest>[];
  final pages = <WebViewPageRequest>[];
  @override
  Future<WebViewPageResult> capturePage(WebViewPageRequest request) async {
    pages.add(request);
    return WebViewPageResult.page(
      finalUrl: request.url,
      text: '',
      statusCode: 203,
      html:
          '<li><span>Example</span><a href="/work">x</a></li>'
          '<li><span></span></li><li><span>Bad</span></li>'
          '<li><span>Blocked</span><a href="file:///bad">x</a></li>',
    );
  }

  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest request) async {
    requests.add(request);
    if (requests.length > 1) {
      return const WebViewSniffResult.found(
        mediaUrl: 'https://fixture.test/third.mp4',
        mediaKind: StreamMediaKind.mp4,
      );
    }
    return const WebViewSniffResult.found(
      mediaUrl: 'https://fixture.test/first.mp4',
      mediaKind: StreamMediaKind.mp4,
      alternatives: [
        WebViewSniffResult.found(
          mediaUrl: 'https://fixture.test/second.mp4',
          mediaKind: StreamMediaKind.mp4,
        ),
      ],
    );
  }
}

class _BlockedSearch extends Client {
  @override
  Future<StreamRuleHttpResult> send(
    StreamRuleTransportRequest request, {
    required StreamRequestCancellation cancellation,
  }) async {
    if (request.uri.path == '/search') {
      requests.add(request.uri);
      return const StreamRuleHttpResult.failure(
        StreamFetchStatus.httpError,
        statusCode: 403,
      );
    }
    return super.send(request, cancellation: cancellation);
  }
}

class _TlsPages extends _RecordingSniffer {
  @override
  Future<WebViewPageResult> capturePage(WebViewPageRequest request) async {
    if (request.url.path == '/search') return super.capturePage(request);
    pages.add(request);
    return WebViewPageResult.page(
      finalUrl: request.url, text: '', statusCode: 202,
      html: '<div><a href="/play/1">第1集</a></div>',
    );
  }
}

class _TlsClient extends Client {
  @override
  Future<StreamRuleHttpResult> send(StreamRuleTransportRequest request,
      {required StreamRequestCancellation cancellation}) async {
    requests.add(request.uri);
    return const StreamRuleHttpResult.failure(StreamFetchStatus.tlsError);
  }
}

void main() {
  test('TLS page trace preserves stage and omits untrusted data', () async {
    final client = _TlsClient();
    final web = _TlsPages();
    final steps = <StreamRuleDiagnosticStep>[];
    final source = rule('trace');
    await runStreamRuleDiagnostic(
      rule: source,
      input: const StreamRuleDiagnosticInput(title: 'Example', season: 1, episode: 1),
      onProgress: steps.add, webViewSniffer: web, httpClient: client,
      leaseFactory: Scenario().request([source]).leaseFactory,
    );
    expect(client.requests.single.path, '/search');
    expect(steps.first.detail, contains('tlsError'));
    expect(steps.first.detail, contains('203'));
    expect(steps.first.detail, isNot(contains('202')));
    expect(steps[2].detail, contains('202'));
    expect(steps[2].detail, contains('沿用'));
    expect(steps[3].detail, contains('沿用'));
    expect(steps.last.detail, contains('租约已建立'));
    expect(steps.map((s) => s.detail).join(), isNot(contains('example.test')));
  });

  for (final episode in [1, 9]) {
    test(
      'diagnostic preserves HTTP history, reuses exact chapter or stops for episode $episode',
      () async {
        final client = _BlockedSearch()..page = (_) => '<html></html>';
        final web = _RecordingSniffer();
        final steps = <StreamRuleDiagnosticStep>[];
        await runStreamRuleDiagnostic(
          rule: rule('fixture'),
          input: StreamRuleDiagnosticInput(
            title: 'Example',
            season: 1,
            episode: episode,
          ),
          onProgress: steps.add,
          webViewSniffer: web,
          httpClient: client,
          leaseFactory: Scenario().request([rule('fixture')]).leaseFactory,
        );
        expect(steps.first.detail, contains('403'));
        expect(steps.first.detail, contains('203'));
        expect(steps.first.detail, contains('列表节点 4'));
        expect(steps.first.detail, contains('缺名称 1'));
        expect(steps.first.detail, contains('缺链接 1'));
        expect(steps.first.detail, contains('安全校验丢弃 1'));
        expect(web.pages.single.headers['User-Agent'], 'VelaFixture/1.0');
        expect(client.requests.map((e) => e.path), [
          '/search',
          '/work',
          if (episode == 1) '/play/1',
        ]);
        expect(web.requests, hasLength(episode == 1 ? 1 : 0));
        if (episode == 1) {
          expect(steps[3].detail, contains('staticPage noMedia HTTP 200'));
          expect(steps[3].detail, contains('browser ok'));
          expect(steps[4].detail, contains('未验证播放器输出'));
        }
        if (episode == 9) expect(steps[3].detail, contains('跳过'));
      },
    );
  }
  test('diagnostic and playback skip static play GET and share sniff recovery', () async {
    final source = rule('same', web: true);
    Future<Scenario> exercise(bool diagnostic) async {
      final s = Scenario()..sniffer = _RecordingSniffer();
      s.client.page = (_) => '<html></html>';
      s.wait = (uri) async {
        if (uri.path != '/third.mp4') throw StateError('bad media');
      };
      final request = s.request([source]);
      if (diagnostic) {
        final steps = <StreamRuleDiagnosticStep>[];
        await runStreamRuleDiagnostic(
          rule: source,
          input: const StreamRuleDiagnosticInput(title: 'Example', season: 1, episode: 1),
          onProgress: steps.add,
          webViewSniffer: s.sniffer,
          httpClient: s.client,
          leaseFactory: request.leaseFactory,
        );
        expect(steps[3].detail, isNot(contains('staticPage')));
        expect(steps[3].detail, contains('browser ok'));
        expect(steps[3].detail, isNot(contains('transportFailure')));
        expect(steps[4].detail, contains('租约已建立'));
      } else {
        expect((await openStreamPlayRequest(request)).opened, isTrue);
        await s.handoffs.single.release();
      }
      return s;
    }

    final live = await exercise(false);
    final diagnostic = await exercise(true);
    expect(diagnostic.client.requests, live.client.requests);
    expect(diagnostic.grants, live.grants);
    expect(diagnostic.released, live.released);
    expect(diagnostic.grants, hasLength(3));
    expect(diagnostic.client.requests.where((u) => u.path == '/play/1'), isEmpty);
    expect((diagnostic.sniffer! as _RecordingSniffer).requests.last.excludedUrls,
        (live.sniffer! as _RecordingSniffer).requests.last.excludedUrls);
  });

  test('explicit WebView rule spends no resolution budget on a stalled GET', () async {
    final gate = Completer<void>();
    addTearDown(gate.complete);
    final web = _RecordingSniffer();
    final s = Scenario()..sniffer = web;
    s.client.wait = (uri) async {
      if (uri.path == '/play/1') await gate.future;
    };
    final source = rule('timed', web: true);
    final sample = s.request([source]);
    final phases = <StreamRuleResolutionStatus>[];
    final result = await openStreamPlayRequest(StreamPlayRequest(
      rules: [source],
      work: sample.work,
      episode: sample.episode,
      lifecycle: sample.lifecycle,
      open: sample.open,
      httpClient: s.client,
      webViewSniffer: web,
      leaseFactory: sample.leaseFactory,
      onResolutionPhase: (_, status, _, _, _) => phases.add(status),
      httpRequestTimeout: const Duration(milliseconds: 50),
      budgetConfig: const StreamOpenBudgetConfig(
        resolveTimeout: Duration(milliseconds: 600),
      ),
    ));
    expect(phases, [StreamRuleResolutionStatus.ok]);
    expect(s.client.requests.where((u) => u.path == '/play/1'), isEmpty);
    expect(result.opened, isTrue);
    expect(web.requests.single.timeoutMs, inInclusiveRange(1, 600));
    await s.handoffs.single.release();
  });

  test('automatic WebView budget is bounded and manual budget survives', () {
    final source = rule('demo', web: true);
    final sample = Scenario().request([source]);
    StreamOpenBudgetConfig config(String? manual) => StreamPlayRequest(
      rules: [source],
      work: sample.work,
      episode: sample.episode,
      lifecycle: sample.lifecycle,
      open: sample.open,
      manualRuleId: manual,
      budgetConfig: const StreamOpenBudgetConfig(
        queryTimeout: Duration(seconds: 105),
        resolveTimeout: Duration(seconds: 105),
        totalTimeout: Duration(seconds: 120),
      ),
    ).budgetConfig;
    expect(config(null).resolveTimeout.inSeconds, 10);
    expect(config(null).queryTimeout.inSeconds, 12);
    expect(config(null).totalTimeout.inSeconds, 30);
    expect(config(source.document.id).totalTimeout.inSeconds, 120);
  });
  test('resuming a native lock wait only grants unspent time', () async {
    final item = SourceItemRef(
      endpointId: 'fixture',
      providerItemId: 'work',
      kind: MediaSourceKind.localFile,
      locator: 'fixture.mkv',
      seriesCanonicalId: 'series',
      episodeKey: 'ep',
    );
    final result = await openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: StreamOpenIntent(
        episode: LogicalEpisodeKey('series', 'ep'),
        candidates: [item],
        selection: SourceSelectionPolicy(
          identity: IdentityResolutionEngine(const <IdentityOverride>[]),
        ),
      ),
      config: const StreamOpenBudgetConfig(
        resolveTimeout: Duration(milliseconds: 300),
      ),
      callbacks: StreamOpenCallbacks(
        probe: (_, _) async => const StreamProbeResult.matched(),
        resolve: (candidate, control) async {
          await Future<void>.delayed(const Duration(milliseconds: 190));
          await control.waitForSlot(
            Future<void>.delayed(const Duration(milliseconds: 150)),
          );
          await Future<void>.delayed(const Duration(milliseconds: 190));
          return StreamResolvedRequest(sourceKey: candidate.key);
        },
        open: (_, _, _) async => const StreamOpenAttemptResult.opened(),
      ),
    );
    expect(
      result.shardFailures,
      contains(StreamOpenShardFailure.resolveTimeout),
    );
  });

  test('home referer is context, encoded credential echoes are rejected', () {
    final uri = Uri.parse('https://fixture.test/search');
    expect(
      SafeRedirectGuard.accepts(uri, {'Referer': 'https://fixture.test/'}),
      isTrue,
    );
    for (final header in ['Authorization', 'X-Api-Key', 'X-Token', 'Cookie']) {
      final secret = switch (header) {
        'Authorization' => 'Bearer private-data',
        'Cookie' => 'sid=private-data',
        _ => 'private-data',
      };
      expect(
        SafeRedirectGuard.accepts(uri.replace(query: 'q=private%252Ddata'), {
          header: secret,
        }),
        isFalse,
      );
    }
  });

  test(
    'use validated alternatives before a new sniff, exclude every failed URL',
    () async {
      final web = _RecordingSniffer();
      final s = Scenario()..sniffer = web;
      s.client.page = (_) => '<html></html>';
      s.wait = (uri) async {
        if (uri.path != '/third.mp4') throw StateError('rejected');
      };
      final result = await openStreamPlayRequest(
        s.request([rule('demo', web: true)]),
      );
      expect(result.opened, isTrue);
      expect(s.grants.map((e) => e.path), [
        '/first.mp4',
        '/second.mp4',
        '/third.mp4',
      ]);
      expect(web.requests, hasLength(2));
      expect(web.requests.first.excludedUrls, isEmpty);
      expect(
        web.requests.last.excludedUrls,
        s.grants.take(2).map((e) => e.toString()).toSet(),
      );
      await s.handoffs.single.release();
    },
  );

  test('static and inline candidates share one grant', () async {
    final web = _RecordingSniffer();
    final s = Scenario()..sniffer = web;
    s.client.page = (_) =>
        '<video src="/first.mp4"></video>'
        '<script>var player_aaaa={"url":"https://fixture.test/second.mp4"};</script>';
    s.wait = (uri) async {
      if (uri.path == '/first.mp4') throw StateError('rejected');
    };
    expect(
      (await openStreamPlayRequest(s.request([rule('demo')])))
          .opened,
      isTrue,
    );
    expect(s.grants.map((e) => e.path), ['/first.mp4', '/second.mp4']);
    expect(web.requests, isEmpty);
    await s.handoffs.single.release();
  });
}
