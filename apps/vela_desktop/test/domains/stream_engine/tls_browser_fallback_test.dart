import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_directory_discovery.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_catalog_cache.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/webview_media_sniffer.dart';
import 'package:vela_desktop/src/media/stream_rules/resolution/tls_fallback.dart';

import '../../stream_play_request_test.dart' hide main;
import '../../stream_startup_speedup_s1_test.dart' show Sniffer;

const _tls = StreamRuleHttpResult.failure(StreamFetchStatus.tlsError);
const _get = {'url': '/api', 'urlPath': 'data.url'};
const _json = '{"data":{"url":"/safe.mp4","id":"7"}}';
CompiledStreamRule _source([Object? api]) => fixtureCompile(
  fixtureRulePayload(
    name: 'TLS',
    extra: {
      if (api != null) ...{'playMode': 'api', 'playApiConfig': api},
    },
  ),
);
String _body(String path) => switch (path) {
  '/r1/search' => fixtureSearchBody('Target Work 第二季', '/work'),
  '/work' => fixtureChapterBody(),
  _ => _json,
};

class _Web extends Sniffer {
  final timeouts = <int>[];
  final pages = <Uri>[], media = <Uri>[];
  FutureOr<WebViewPageResult> Function(Uri)? handler;
  String? error;
  @override
  Future<WebViewPageResult> capturePage(WebViewPageRequest request) async {
    timeouts.add(request.timeoutMs);
    pages.add(request.url);
    if (handler != null) return handler!(request.url);
    return WebViewPageResult.page(
      html: switch (request.url.path) {
        '/r1/search' || '/work' => _body(request.url.path),
        _ => '<html>shell</html>',
      },
      text: _body(request.url.path),
      statusCode: 200,
      finalUrl: request.url,
    );
  }

  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest request) async {
    media.add(request.url);
    if (error != null) return WebViewSniffResult.error(errorCode: error!);
    return const WebViewSniffResult.found(
      mediaUrl: 'https://alpha.example.test/ok.mp4',
      mediaKind: StreamMediaKind.mp4,
    );
  }
}

Future<StreamRuleResolutionResult> _run(
  CompiledStreamRule source,
  FakeRuleHttpClient http,
  _Web? web, {
  StreamRequestCancellation? cancel,
  StreamResolutionMode mode = StreamResolutionMode.automatic,
  bool detail = false,
  StreamResolutionTrace? trace,
  StreamTlsFallbackState? tls,
}) =>
    StreamRuleResolver(
      transport: http,
      approvedHosts: const ['alpha.example.test'],
      webViewSniffer: web,
      detailProbe: detail,
    ).resolve(
      rule: source,
      tls: tls,
      keyword: 'Target Work',
      workMatchIndex: StreamRuleCallbackWorkMatchIndex((_) => 0),
      chapterSelection: const StreamRuleChapterSelection(roadIndex: 0, episodeIndex: 0),
      cancellation: cancel,
      mode: mode,
      onPhase: trace,
      preloadedWorkItem: const StreamRuleSearchItem(name: 'Target Work', source: 'work'),
      preloadedChapterRoads: [
        StreamRuleChapterRoad(
          index: 0,
          number: 1,
          name: 'A',
          episodes: [
            StreamRuleChapter(name: 'ep', url: Uri.parse('https://alpha.example.test/play'), rawUrl: '/play'),
          ],
        ),
      ],
    );

void main() {
  test('HTTPS origins are bounded, port specific, and closed permanently', () {
    final state = StreamTlsFallbackState(_source());
    for (var i = 0; i < 9; i++) {
      state.confirmBrowser(Uri.parse('https://s$i.example.test/a'));
    }
    final first = Uri.parse('https://s0.example.test:443/b');
    expect(state.prefersBrowser(first), isTrue);
    expect(state.prefersBrowser(first.replace(scheme: 'http')), isFalse);
    expect(state.prefersBrowser(first.replace(port: 8443)), isFalse);
    expect(state.prefersBrowser(Uri.parse('https://s8.example.test/a')), isFalse);
    state.clear();
    state.confirmBrowser(first);
    expect(state.prefersBrowser(first), isFalse);
  });
  test('origin cannot be borrowed by another rule or late capture', () async {
    final source = _source(_get);
    final next = _source(_get);
    final state = StreamTlsFallbackState(source);
    final web = _Web();
    final http = FakeRuleHttpClient((_) => _tls);
    expect((await _run(next, http, web, tls: state)).status, StreamRuleResolutionStatus.cancelled);
    expect(http.requests, isEmpty);
    web.handler = (uri) {
      state.clear();
      return WebViewPageResult.page(statusCode: 200, finalUrl: uri, html: '', text: _json);
    };
    expect((await _run(source, http, web, tls: state)).status, StreamRuleResolutionStatus.cancelled);
    expect(state.prefersBrowser(web.pages.single), isFalse);
  });

  test('credential URL, request body, session and unsupported headers cannot replay', () {
    final source = _source();
    final route = StreamRuleRoute(source);
    final state = StreamTlsFallbackState(source, route);
    String? reject({String path = '/get', Map<String, String> headers = const {}, Object? body}) =>
        state.rejection(
          StreamRuleTransportRequest(
            stage: StreamRuleStageKind.play,
            format: StreamRuleRequestFormat.xpath,
            method: 'GET',
            uri: source.baseUri!.resolve(path),
            headers: headers,
            body: body,
          ),
          available: true,
        );
    expect(reject(), isNull);
    expect(reject(body: ''), isNotNull);
    expect(reject(path: '/get?token=private'), isNotNull);
    expect(reject(headers: {'Cookie': 'sid=private'}), isNotNull);
    expect(reject(headers: {'Authorization': 'private'}), isNotNull);
    expect(reject(headers: {'Referer': 'https://alpha.example.test/?token=private'}), isNotNull);
    route.usedSession = true;
    expect(reject(), isNotNull);
  });

  for (final cap in [1, 2]) {
    test('browser directory fetches enforce the shared limit $cap', () async {
      final web = _Web();
      final client = FakeRuleHttpClient((_) => _tls);
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: [_source()],
          catalogCache: StreamCatalogCache(),
          budgetConfig: StreamOpenBudgetConfig(maxDirectoryRequests: cap),
          work: fixtureWork(),
          episode: fixtureEpisode,
          httpClient: client,
          webViewSniffer: web,
          leaseFactory: FakeLeaseFactory().open,
          open: (_) async => false,
        ),
      );
      expect(result.stats.directoryRequests, cap);
      expect(client.requests, hasLength(1));
      expect(web.pages, hasLength(cap - 1));
      expect(web.media, isEmpty);
      expect(result.opened, isFalse);
    });
  }

  test('invalid API selector response does not establish a preference', () async {
    final source = _source(_get);
    final state = StreamTlsFallbackState(source);
    final web = _Web()
      ..handler = (uri) =>
          WebViewPageResult.page(statusCode: 200, finalUrl: uri, html: '', text: '{"data":{}}');
    final result = await _run(source, FakeRuleHttpClient((_) => _tls), web, tls: state);
    expect(result.ok, isFalse);
    expect(state.prefersBrowser(web.pages.single), isFalse);
  });

  test('standalone directory and page share one owner until close', () async {
    final source = _source();
    final http = FakeRuleHttpClient((_) => _tls);
    final input = StreamEpisodeProbeInput(
      rules: [source],
      work: fixtureWork(),
      episode: fixtureEpisode,
      httpClient: http,
    );
    final binding = StreamProbeSource(input, source);
    final web = _Web();
    final probe = StreamEpisodeProbe(input, web);
    final cancel = StreamRequestCancellation();
    final match = (await probe.runProbe(binding, cancel)).match!;
    final result = await probe.resolvePage(binding, match, match.chapterSelection, cancel);
    expect(result.ok, isTrue);
    expect(http.requests.single.stage, StreamRuleStageKind.search);
    expect(web.pages.map((u) => u.path), ['/r1/search', '/work', '/r1/play/1']);
    expect(web.media.single.path, '/r1/play/1');
    expect(binding.tls.prefersBrowser(source.baseUri!), isTrue);
    binding.session.closeOwnedOnce();
    expect(binding.tls.prefersBrowser(source.baseUri!), isFalse);
  });
  test('ordinary play preserves both TLS and browser refusal evidence', () async {
    final web = _Web()..error = 'certificate_error';
    final events = <(StreamResolutionPhase, StreamFetchStatus?, String?)>[];
    final result = await _run(
      _source(),
      FakeRuleHttpClient((_) => _tls),
      web,
      trace: (phase, status, http, fetch, code) => events.add((phase, fetch, code)),
    );
    expect(result.ok, isFalse);
    expect(result.fetchStatus, StreamFetchStatus.tlsError);
    expect(events.first, (StreamResolutionPhase.staticPage, StreamFetchStatus.tlsError, null));
    expect(events.last.$3, 'certificate_error');
    expect(web.media, hasLength(1));
    expect(web.pages.single.path, '/play');
  });
  test('ordinary sniff without a TLS capture never establishes a preference', () async {
    final source = _source();
    final state = StreamTlsFallbackState(source);
    final web = _Web();
    final result = await _run(
      source,
      FakeRuleHttpClient((_) => fixtureOk('<html>shell</html>')),
      web,
      tls: state,
    );
    expect(result.ok, isTrue);
    expect(web.pages, isEmpty);
    expect(state.prefersBrowser(web.media.single), isFalse);
  });
  test('TLS capture failure keeps browser evidence without a second navigation', () async {
    final source = _source();
    final state = StreamTlsFallbackState(source);
    final web = _Web()..handler = (_) => const WebViewPageResult.error(errorCode: 'certificate_error');
    final phases = <StreamResolutionPhase>[];
    final result = await _run(
      source,
      FakeRuleHttpClient((_) => _tls),
      web,
      tls: state,
      trace: (phase, status, http, fetch, code) => phases.add(phase),
    );
    expect(phases, [StreamResolutionPhase.staticPage, StreamResolutionPhase.browser]);
    expect(result.diagnosticCode, 'certificate_error');
    expect(result.fetchStatus, StreamFetchStatus.tlsError);
    expect(web.media, isEmpty);
    expect(state.prefersBrowser(web.pages.single), isFalse);
  });
  for (final reason in ['host', 'http', 'port', 'missing']) {
    test('ordinary TLS capture rejects $reason before sniff and confirmation', () async {
      final source = _source();
      final state = StreamTlsFallbackState(source);
      final web = _Web()
        ..handler = (uri) => WebViewPageResult.page(
          statusCode: 200,
          html: '<video src="/unsafe.mp4"></video>',
          text: '',
          finalUrl: switch (reason) {
            'host' => uri.replace(host: 'other.example.test'),
            'http' => uri.replace(scheme: 'http'),
            'port' => uri.replace(port: 8443),
            _ => null,
          },
        );
      final result = await _run(source, FakeRuleHttpClient((_) => _tls), web, tls: state);
      expect(result.ok, isFalse);
      expect(result.fetchStatus, StreamFetchStatus.blockedRedirect);
      expect(web.media, isEmpty);
      expect(state.prefersBrowser(web.pages.single), isFalse);
    });
  }
  for (final staticMedia in [true, false]) {
    test('ordinary TLS validates each capture before media (static=$staticMedia)', () async {
      final source = _source();
      final state = StreamTlsFallbackState(source);
      final http = FakeRuleHttpClient((_) => _tls);
      final web = _Web()
        ..handler = (uri) => WebViewPageResult.page(
          statusCode: 200,
          html: staticMedia ? '<video src="static.mp4"></video>' : '<html>shell</html>',
          text: '',
          finalUrl: uri.replace(port: 443, path: '/redirect/index'),
        );
      final result = await _run(source, http, web, tls: state);
      expect(result.ok, isTrue);
      expect(result.lease!.consume().grant!.mediaUri.path, staticMedia ? '/redirect/static.mp4' : '/ok.mp4');
      expect(web.media.map((u) => u.path), [if (!staticMedia) '/redirect/index']);
      expect(state.prefersBrowser(web.pages.single), isTrue);
      web.handler = (uri) => const WebViewPageResult.page(statusCode: 200, html: 'shell', text: '');
      expect((await _run(source, http, web, tls: state)).ok, isFalse);
      expect(http.requests, hasLength(1));
      expect(web.pages, hasLength(2));
      expect(web.media, hasLength(staticMedia ? 0 : 1));
    });
  }
  testWidgets('TLS retry shares the original road deadline and ignores late media', (tester) async {
    final source = _source(_get);
    final web = _Web();
    final gate = Completer<WebViewPageResult>();
    web.handler = (_) => gate.future;
    final http = FakeRuleHttpClient((r) async {
      if (r.stage != StreamRuleStageKind.play) return fixtureOk(_body(r.uri.path));
      await Future<void>.delayed(const Duration(milliseconds: 60));
      return _tls;
    });
    final leases = FakeLeaseFactory();
    final opening = openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: [source],
        catalogCache: StreamCatalogCache(),
        manualRoadIndex: 0,
        budgetConfig: const StreamOpenBudgetConfig(resolveTimeout: Duration(milliseconds: 300)),
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: http,
        webViewSniffer: web,
        leaseFactory: leases.open,
        open: (_) async => true,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    expect(web.pages, hasLength(1));
    await tester.pump(const Duration(milliseconds: 240));
    expect(web.cancelled, isNotEmpty);
    final result = await opening;
    expect(result.opened, isFalse);
    gate.complete(WebViewPageResult.page(statusCode: 200, finalUrl: web.pages.single, html: '', text: _json));
    await tester.pump();
    expect(leases.issued, 0);
    expect(web.timeouts.single, inInclusiveRange(1, 300));
  });

  for (final stage in [StreamRuleStageKind.search, StreamRuleStageKind.chapter, StreamRuleStageKind.play]) {
    test('foreground $stage carries TLS only through this candidate', () async {
      final source = _source();
      final http = FakeRuleHttpClient((r) => r.stage == stage ? _tls : fixtureOk(_body(r.uri.path)));
      final web = _Web();
      for (var i = 1; i <= 2; i++) {
        final result = await openStreamPlayRequest(
          StreamPlayRequest(
            lifecycle: StreamOpenLifecycle(),
            catalogCache: StreamCatalogCache(),
            rules: [source],
            work: fixtureWork(),
            episode: fixtureEpisode,
            httpClient: http,
            webViewSniffer: web,
            leaseFactory: FakeLeaseFactory().open,
            open: (h) async {
              await h.release();
              return true;
            },
          ),
        );
        expect(result.opened, isTrue);
        expect(http.requests.where((r) => r.stage == StreamRuleStageKind.search), hasLength(i));
        expect(
          http.requests.where((r) => r.stage == StreamRuleStageKind.chapter),
          hasLength(stage == StreamRuleStageKind.search ? 0 : i),
        );
        expect(
          http.requests.where((r) => r.stage == StreamRuleStageKind.play),
          hasLength(stage == StreamRuleStageKind.play ? i : 0),
        );
        expect(
          web.pages,
          hasLength(
            i *
                switch (stage) {
                  StreamRuleStageKind.search => 3,
                  StreamRuleStageKind.chapter => 2,
                  _ => 1,
                },
          ),
        );
        expect(web.media, hasLength(i));
        expect(result.stats.directoryRequests, stage == StreamRuleStageKind.play ? 2 : 3);
      }
    });
  }
  test('GET API reads text with original selectors and limits preference to origin', () async {
    final source = _source({
      'steps': [
        {
          'url': '/api',
          'extract': {'vid': 'data.id'},
        },
        {
          'url': '/api/{vid}',
          'extract': {'vid': 'data.id'},
        },
        {'url': 'https://other.example.test/api/{vid}', 'urlPath': 'data.url'},
      ],
    });
    final http = FakeRuleHttpClient((_) => _tls);
    final web = _Web();
    final result = await _run(source, http, web);
    expect(result.status, StreamRuleResolutionStatus.ok);
    expect(result.lease!.consume().grant!.mediaUri.toString(), 'https://other.example.test/safe.mp4');
    expect(http.requests.map((e) => e.uri.host), ['alpha.example.test', 'other.example.test']);
    expect(web.pages.map((u) => u.path), ['/api', '/api/7', '/api/7']);
    expect(web.media, isEmpty);
  });
  test('an API host declared by another step cannot authorize an implicit next URL', () async {
    final source = _source({
      'steps': [
        {'url': '/start', 'urlPath': 'next'},
        {
          'url': '{nextUrl}',
          'extract': {'vid': 'data.id'},
        },
        {'url': 'https://other.example.test/api/{vid}', 'urlPath': 'data.url'},
      ],
    });
    final web = _Web();
    final http = FakeRuleHttpClient(
      (r) => r.uri.path == '/start' ? fixtureOk('{"next":"https://other.example.test/api"}') : _tls,
    );
    final result = await _run(source, http, web);
    expect(http.requests.map((r) => r.uri.path), ['/start', '/api']);
    expect(result.fetchStatus, StreamFetchStatus.tlsError);
    expect(result.diagnosticCode, 'tls_replay_denied');
    expect(web.pages, isEmpty);
    expect(web.media, isEmpty);
  });
  for (final reason in ['post', 'header', 'static', 'detail', 'missing']) {
    test('no TLS replay for $reason', () async {
      final source = _source({
        ..._get,
        if (reason == 'post') ...{
          'method': 'POST',
          'bodyType': 'application/json',
          'body': {'id': '7'},
        },
        if (reason == 'header') 'headers': {'X-Number': '7'},
      });
      final web = _Web();
      final http = FakeRuleHttpClient((_) => _tls);
      final result = await _run(
        source,
        http,
        reason == 'missing' ? null : web,
        mode: reason == 'static' ? StreamResolutionMode.staticOnly : StreamResolutionMode.automatic,
        detail: reason == 'detail',
      );
      expect(result.fetchStatus, StreamFetchStatus.tlsError);
      expect(http.requests.single.method, reason == 'post' ? 'POST' : 'GET');
      expect(web.pages, isEmpty);
      expect(web.media, isEmpty);
      if (reason == 'header') expect(result.diagnosticCode, 'browser_headers_unsupported');
      if (reason == 'missing') expect(result.diagnosticCode, 'browser_unavailable');
    });
  }
  for (final status in [
    StreamFetchStatus.blockedHeader,
    StreamFetchStatus.hostNotAllowed,
    StreamFetchStatus.blockedRedirect,
    StreamFetchStatus.invalidRequest,
    StreamFetchStatus.timeout,
    StreamFetchStatus.protocolError,
  ]) {
    test('no API bypass for $status', () async {
      final web = _Web();
      final result = await _run(
        _source(_get),
        FakeRuleHttpClient((_) => StreamRuleHttpResult.failure(status)),
        web,
      );
      expect(result.fetchStatus, status);
      expect(web.pages, isEmpty);
      expect(web.media, isEmpty);
    });
  }
  for (final reason in [
    'downgrade',
    'port',
    'credentials',
    'host',
    'truncated',
    'noFinalUri',
    'challenge',
    'empty',
    'html',
    'status',
    'certificate_error',
    kWebViewRuntimeMissingErrorCode,
  ]) {
    test('API rejects unsafe browser result $reason', () async {
      final web = _Web()
        ..handler = (uri) {
          if (reason == 'certificate_error' || reason == kWebViewRuntimeMissingErrorCode) {
            return WebViewPageResult.error(errorCode: reason);
          }
          return WebViewPageResult.page(
            statusCode: reason == 'status' ? 403 : 200,
            html: _json,
            text: reason == 'challenge'
                ? 'verify you are human'
                : reason == 'empty'
                ? ''
                : reason == 'html'
                ? '<html>error</html>'
                : _json,
            truncated: reason == 'truncated',
            finalUrl: switch (reason) {
              'noFinalUri' => null,
              'downgrade' => uri.replace(scheme: 'http'),
              'host' => uri.replace(host: 'other.example.test'),
              'port' => uri.replace(port: 8443),
              'credentials' => uri.replace(query: 'token=private'),
              _ => uri,
            },
          );
        };
      final result = await _run(_source(_get), FakeRuleHttpClient((_) => _tls), web);
      expect(web.pages, hasLength(1));
      expect(result.ok, isFalse);
      expect(web.media, isEmpty);
      if (reason == 'certificate_error' || reason == kWebViewRuntimeMissingErrorCode) {
        expect(result.diagnosticCode, reason);
        expect(result.fetchStatus, StreamFetchStatus.tlsError);
      }
    });
  }
  test('cancelled capture cannot seed next run or grant media', () async {
    final gate = Completer<WebViewPageResult>();
    final web = _Web()..handler = (_) => gate.future;
    final cancel = StreamRequestCancellation();
    final http = FakeRuleHttpClient((_) => _tls);
    final source = _source(_get);
    final future = _run(source, http, web, cancel: cancel);
    await Future<void>.delayed(Duration.zero);
    cancel.cancel();
    expect((await future).status, StreamRuleResolutionStatus.cancelled);
    gate.complete(WebViewPageResult.page(statusCode: 200, finalUrl: web.pages.single, html: '', text: _json));
    web.handler = null;
    expect((await _run(source, http, web)).ok, isTrue);
    expect(http.requests, hasLength(2));
    expect(web.cancelled, isNotEmpty);
  });
  test('typed handshake exception remains distinct from protocol errors', () async {
    final web = _Web();
    final result = await _run(
      _source(_get),
      FakeRuleHttpClient((_) => throw const HandshakeException()),
      web,
    );
    expect(result.ok, isTrue);
    expect(web.pages, hasLength(1));
  });
}
