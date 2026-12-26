import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_episode_match.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_import.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/webview_media_sniffer.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';

const String _baseUrl = 'https://alpha.example.test';

Map<String, Object?> _rulePayload({bool webview = true}) => <String, Object?>{
  'name': webview ? 'WebView Rule' : 'Static Rule',
  'version': '7',
  'enabled': true,
  'useWebview': webview,
  'baseUrl': _baseUrl,
  'searchMode': 'xpath',
  'searchURL': '/r1/search?q=@keyword',
  'searchList': "//li[@class='hit']",
  'searchName': ".//span[@class='name']/text()",
  'searchResult': ".//a/@href",
  'chapterMode': 'xpath',
  'chapterRoads': "//div[@class='road']",
  'chapterResult': './a',
  'userAgent': 'VelaFixture/1.0',
  'referer': 'https://alpha.example.test/',
};

CompiledStreamRule _compileRule({bool webview = true}) {
  final entry = const StreamRuleImporter()
      .importPayload(_rulePayload(webview: webview))
      .entries
      .single;
  if (entry.disposition != StreamRuleImportDisposition.added ||
      entry.compiled == null) {
    throw StateError(
      'Invalid fixture rule: '
      '${entry.diagnostics.map((item) => item.code).join(',')}',
    );
  }
  return entry.compiled!;
}

StreamRuleHttpResult _ok(String body, {String? finalUri}) =>
    StreamRuleHttpResult.success(
      StreamRuleTransportResponse(
        statusCode: 200,
        bodyText: body,
        finalUri: finalUri == null ? null : Uri.parse(finalUri),
      ),
    );

typedef _Responder =
    FutureOr<StreamRuleHttpResult> Function(StreamRuleTransportRequest request);

final class _FakeTransport implements StreamRuleHttpClient {
  _FakeTransport(this._responder);

  final _Responder _responder;
  final List<StreamRuleTransportRequest> requests =
      <StreamRuleTransportRequest>[];

  @override
  Future<StreamRuleHttpResult> send(
    StreamRuleTransportRequest request, {
    required StreamRequestCancellation cancellation,
  }) async {
    requests.add(request);
    if (cancellation.isCancelled) {
      return const StreamRuleHttpResult.failure(StreamFetchStatus.cancelled);
    }
    return await _responder(request);
  }
}

final class _FixedMatchIndex implements StreamRuleWorkMatchIndex {
  const _FixedMatchIndex(this.index);

  final int? index;

  @override
  int? selectWork(List<StreamRuleSearchItem> candidates) => index;
}

const String _searchBody =
    "<root><li class='hit'><span class='name'>Target Work</span>"
    '<a href="/r1/work/1">x</a></li></root>';
const String _chapterBody =
    '<root><div class="road" data-road="线路一">'
    '<a href="/r1/play/1">第1集</a></div></root>';

_Responder _staticResponder({String playBody = '<html><body></body></html>'}) =>
    (request) {
      if (request.uri.path == '/r1/search') return _ok(_searchBody);
      if (request.uri.path == '/r1/work/1') return _ok(_chapterBody);
      return _ok(playBody);
    };

final class _FakeSniffer extends StreamWebViewSniffer {
  _FakeSniffer({this.handler, this.pageHandler});

  Future<WebViewSniffResult> Function(WebViewSniffRequest request)? handler;
  Future<WebViewPageResult> Function(WebViewPageRequest request)? pageHandler;
  final StreamController<WebViewChallengeEvent> challengeController =
      StreamController<WebViewChallengeEvent>.broadcast();
  final StreamController<String> closedController =
      StreamController<String>.broadcast();
  final List<WebViewSniffRequest> requests = <WebViewSniffRequest>[];
  final List<WebViewPageRequest> pageRequests = <WebViewPageRequest>[];
  final List<String> shown = <String>[];
  final List<String> hidden = <String>[];
  final List<String> cancelled = <String>[];

  @override
  Stream<WebViewChallengeEvent> get challengeRequired =>
      challengeController.stream;

  @override
  Stream<String> get challengeWindowClosed => closedController.stream;

  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest request) async {
    requests.add(request);
    final fn = handler;
    if (fn == null) {
      return const WebViewSniffResult.error(errorCode: 'no_media');
    }
    return fn(request);
  }

  @override
  Future<WebViewPageResult> capturePage(WebViewPageRequest request) async {
    pageRequests.add(request);
    final fn = pageHandler;
    if (fn == null) {
      return const WebViewPageResult.error(errorCode: 'page_capture_unsupported');
    }
    return fn(request);
  }

  @override
  Future<bool> showChallengeWindow(String sessionId) async {
    shown.add(sessionId);
    return true;
  }

  @override
  Future<void> hideChallengeWindow(String sessionId) async {
    hidden.add(sessionId);
  }

  @override
  Future<void> cancelSession(String sessionId) async {
    cancelled.add(sessionId);
  }

  Future<void> dispose() async {
    await challengeController.close();
    await closedController.close();
  }
}

Future<void> _waitFor(bool Function() condition) async {
  final watch = Stopwatch()..start();
  while (!condition()) {
    if (watch.elapsed > const Duration(seconds: 2)) {
      fail('Timed out waiting for condition');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<StreamRuleResolutionResult> _resolve(
  CompiledStreamRule rule, {
  StreamResolutionTrace? onPhase,
  required _Responder responder,
  required StreamWebViewSniffer? sniffer,
  WebViewChallengeCallback? onChallenge,
  Duration webViewTimeout = const Duration(seconds: 5),
  StreamRequestCancellation? cancellation,
}) {
  final resolver = StreamRuleResolver(
    transport: _FakeTransport(responder),
    approvedHosts: const <String>{'alpha.example.test'},
    webViewSniffer: sniffer,
    webViewTimeout: webViewTimeout,
    onWebViewChallengeRequired: onChallenge,
  );
  return resolver.resolve(
    onPhase: onPhase,
    rule: rule,
    keyword: 'Target Work',
    workMatchIndex: const _FixedMatchIndex(0),
    chapterSelection: const StreamRuleChapterSelection(
      roadIndex: 0,
      episodeIndex: 0,
    ),
    cancellation: cancellation,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final cause in [StreamFetchStatus.tlsError, StreamFetchStatus.hostNotAllowed]) {
    test('preserves static transport cause and gates browser for $cause', () async {
      final sniffer = _FakeSniffer(
        pageHandler: (req) async => WebViewPageResult.page(
          statusCode: 200,
          html: '<div>player</div>',
          text: 'player',
          finalUrl: req.url,
        ),
      );
      addTearDown(sniffer.dispose);
      final phases = <StreamResolutionPhase>[];
      await _resolve(
        _compileRule(webview: false),
        responder: (req) => req.uri.path == '/r1/play/1'
            ? StreamRuleHttpResult.failure(cause)
            : _staticResponder()(req),
        sniffer: sniffer,
        onPhase: (phase, status, http, fetch, code) {
          phases.add(phase);
          if (phase == StreamResolutionPhase.staticPage) {
            expect(fetch, cause);
            expect(status, StreamRuleResolutionStatus.transportFailure);
          }
        },
      );
      final allowed = cause == StreamFetchStatus.tlsError;
      expect(phases, [
        StreamResolutionPhase.staticPage,
        if (allowed) StreamResolutionPhase.browser,
      ]);
      expect(sniffer.requests, hasLength(allowed ? 1 : 0));
    });
  }

  group('Dart WebView media sniffer bridge', () {
    test('classifies https media and filters blob, images, ads', () {
      expect(
        classifyWebViewMediaUrl('https://cdn.example.test/v/ep1.m3u8?x=1'),
        StreamMediaKind.hls,
      );
      expect(
        classifyWebViewMediaUrl('https://cdn.example.test/v/ep1.mp4#t=1'),
        StreamMediaKind.mp4,
      );
      expect(
        classifyWebViewMediaUrl(
          'https://cdn.example.test/stream?id=1',
          contentType: 'application/vnd.apple.mpegurl',
        ),
        StreamMediaKind.hls,
      );
      expect(classifyWebViewMediaUrl('blob:https://alpha.example.test/abc'), isNull);
      expect(classifyWebViewMediaUrl('https://cdn.example.test/a.png'), isNull);
      expect(classifyWebViewMediaUrl('https://cdn.example.test/ads/a.mp4'), isNull);
      expect(
        classifyWebViewMediaUrl('http://cdn.example.test/ep1.mp4'),
        StreamMediaKind.mp4,
      );
      expect(classifyWebViewMediaUrl('http://127.0.0.1/ep1.mp4'), isNull);
      expect(classifyWebViewMediaUrl('http://localhost/ep1.mp4'), isNull);
    });

    test(
      'MethodChannelWebViewSniffer sends request, parses result, filters blob and degrades on runtime missing',
      () async {
        const channel = MethodChannel('vela/webview_sniffer');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        final calls = <MethodCall>[];
        Object? nextResponse = <String, Object?>{
          'status': 'found',
          'mediaUrl': 'https://cdn.example.test/v/ep1.m3u8?token=ok',
          'mediaKind': 'hls',
          'headers': <String, Object?>{
            'Referer': 'https://alpha.example.test/play/1',
            'Origin': 'https://alpha.example.test',
            'User-Agent': 'SniffUA/1.0',
          },
        };
        Object? nextError;
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          final error = nextError;
          if (error != null) throw error;
          return nextResponse;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        final sniffer = MethodChannelWebViewSniffer(channel: channel);

        final found = await sniffer.sniff(
          WebViewSniffRequest(
            sessionId: 'session-1',
            url: Uri.parse('https://alpha.example.test/play/1'),
            headers: const <String, String>{
              'Referer': 'https://alpha.example.test/play/1',
              'Origin': 'https://alpha.example.test',
              'User-Agent': 'SniffUA/1.0',
              'Cookie': 'secret=1',
            },
            timeoutMs: 1500,
            interactiveChallengeAllowed: true,
          ),
        );
        expect(calls.single.method, 'sniffMediaPage');
        final args = Map<String, Object?>.from(calls.single.arguments as Map);
        expect(args['sessionId'], 'session-1');
        expect(args['url'], 'https://alpha.example.test/play/1');
        expect(args['timeoutMs'], 1500);
        expect(args['interactiveChallengeAllowed'], isTrue);
        final sentHeaders = Map<String, Object?>.from(
          args['headers'] as Map,
        );
        expect(sentHeaders['Referer'], 'https://alpha.example.test/play/1');
        expect(sentHeaders['Origin'], 'https://alpha.example.test');
        expect(sentHeaders['User-Agent'], 'SniffUA/1.0');
        expect(sentHeaders.containsKey('Cookie'), isFalse);
        expect(found.found, isTrue);
        expect(found.mediaKind, StreamMediaKind.hls);
        expect(
          found.mediaUri.toString(),
          'https://cdn.example.test/v/ep1.m3u8?token=ok',
        );
        expect(found.headers['Referer'], 'https://alpha.example.test/play/1');
        expect(found.headers['Origin'], 'https://alpha.example.test');
        expect(found.headers['User-Agent'], 'SniffUA/1.0');

        nextResponse = <String, Object?>{
          'status': 'found',
          'mediaUrl': 'blob:https://alpha.example.test/123',
          'mediaKind': 'mp4',
        };
        final blob = await sniffer.sniff(
          WebViewSniffRequest(
            sessionId: 'session-1',
            url: Uri.parse('https://alpha.example.test/play/1'),
          ),
        );
        expect(blob.found, isFalse);
        expect(blob.errorCode, 'invalid_media_url');

        nextResponse = <String, Object?>{
          'status': 'found',
          'mediaUrl': 'https://cdn.example.test/media/episode.mp3',
          'mediaKind': 'mp4',
        };
        final disguised = await sniffer.sniff(
          WebViewSniffRequest(
            sessionId: 'session-1',
            url: Uri.parse('https://alpha.example.test/play/1'),
          ),
        );
        expect(disguised.found, isTrue);
        expect(disguised.mediaKind, StreamMediaKind.mp4);

        nextError = MissingPluginException('no implementation');
        final missing = await sniffer.sniff(
          WebViewSniffRequest(
            sessionId: 'session-1',
            url: Uri.parse('https://alpha.example.test/play/1'),
          ),
        );
        expect(missing.found, isFalse);
        expect(missing.errorCode, 'webview_runtime_missing');

        nextError = null;
        nextResponse = <String, Object?>{
          'status': 'found',
          'mediaUrl': 'http://cdn.example.test/v/ep1.mp4',
          'mediaKind': 'mp4',
        };
        final httpFound = await sniffer.sniff(
          WebViewSniffRequest(
            sessionId: 'session-1',
            url: Uri.parse('http://alpha.example.test/play/1'),
          ),
        );
        expect(httpFound.found, isTrue);
        expect(httpFound.mediaKind, StreamMediaKind.mp4);

        final insecure = await sniffer.sniff(
          WebViewSniffRequest(
            sessionId: 'session-1',
            url: Uri.parse('ftp://alpha.example.test/play/1'),
          ),
        );
        expect(insecure.found, isFalse);
        expect(insecure.errorCode, 'invalid_url');
      },
    );

    test('MethodChannelWebViewSniffer capturePage maps page and errors', () async {
      const channel = MethodChannel('vela/webview_sniffer');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      Object? nextResponse = <String, Object?>{
        'status': 'page',
        'html': '<html><body>rendered</body></html>',
        'bodyText': '{"ok":true}',
        'finalUrl': 'https://alpha.example.test/search?q=1',
        'statusCode': 200,
      };
      Object? nextError;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        final error = nextError;
        if (error != null) throw error;
        return nextResponse;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final sniffer = MethodChannelWebViewSniffer(channel: channel);
      final page = await sniffer.capturePage(
        WebViewPageRequest(
          sessionId: 'page-1',
          url: Uri.parse('https://alpha.example.test/search?q=1'),
          headers: const <String, String>{
            'Referer': 'https://alpha.example.test/',
            'Cookie': 'secret=1',
          },
        ),
      );
      expect(calls.single.method, 'capturePage');
      final args = Map<String, Object?>.from(calls.single.arguments as Map);
      expect(args['captureHtml'], isTrue);
      expect(args['sessionId'], 'page-1');
      expect(
        Map<String, Object?>.from(args['headers'] as Map).containsKey('Cookie'),
        isFalse,
      );
      expect(page.ok, isTrue);
      expect(page.html, contains('rendered'));
      expect(page.text, '{"ok":true}');
      expect(page.statusCode, 200);
      nextResponse = <String,Object?>{
        'status': 'page', 'html': '<html/>', 'htmlLength': 1500000, 'truncated': true,
      };
      final unknown = await sniffer.capturePage(WebViewPageRequest(
        sessionId: 'page-unknown', url: Uri.parse('https://alpha.example.test/')));
      expect(unknown.httpStatusCode, isNull);
      expect(unknown.statusCode, 0);
      expect(unknown.htmlLength, 1500000);
      expect(unknown.truncated, isTrue);
      nextResponse = <String,Object?>{
        'status': 'page', 'html': '<html/>', 'finalUrl': 'about:blank',
      };
      final blank = await sniffer.capturePage(WebViewPageRequest(
        sessionId: 'page-blank', url: Uri.parse('https://alpha.example.test/')));
      expect(blank.ok, isFalse);
      expect(page.finalUrl.toString(), 'https://alpha.example.test/search?q=1');

      nextResponse = <String, Object?>{
        'status': 'error',
        'errorCode': 'challenge_detected',
      };
      final challenge = await sniffer.capturePage(
        WebViewPageRequest(
          sessionId: 'page-2',
          url: Uri.parse('https://alpha.example.test/search?q=1'),
        ),
      );
      expect(challenge.ok, isFalse);
      expect(challenge.errorCode, 'challenge_detected');

      nextResponse = <String, Object?>{
        'status': 'error',
        'errorCode': 'navigation_failed',
        'web_error': 5,
      };
      final navigation = await sniffer.capturePage(
        WebViewPageRequest(
          sessionId: 'page-nav',
          url: Uri.parse('https://alpha.example.test/search?q=1'),
        ),
      );
      expect(navigation.ok, isFalse);
      expect(navigation.errorCode, 'navigation_failed(web_error=5)');

      nextResponse = <String, Object?>{
        'status': 'error',
        'errorCode': 'navigation_failed',
        'web_error': 5,
        'http_status': 404,
      };
      final navigationWithStatus = await sniffer.capturePage(
        WebViewPageRequest(
          sessionId: 'page-nav-http',
          url: Uri.parse('https://alpha.example.test/search?q=1'),
        ),
      );
      expect(navigationWithStatus.ok, isFalse);
      expect(
        navigationWithStatus.errorCode,
        'navigation_failed(web_error=5,http=404)',
      );

      nextResponse = null;
      nextError = MissingPluginException('no implementation');
      final missing = await sniffer.capturePage(
        WebViewPageRequest(
          sessionId: 'page-3',
          url: Uri.parse('https://alpha.example.test/search?q=1'),
        ),
      );
      expect(missing.ok, isFalse);
      expect(missing.errorCode, kWebViewRuntimeMissingErrorCode);
    });

    test('MethodChannelWebViewSniffer forwards challenge events and window controls', () async {
      const channel = MethodChannel('vela/webview_sniffer');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final pending = Completer<Object?>();
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (call.method == 'showChallengeWindow') return true;
        if (call.method == 'sniffMediaPage') return pending.future;
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final sniffer = MethodChannelWebViewSniffer(channel: channel);
      final events = <WebViewChallengeEvent>[];
      final closed = <String>[];
      final active = sniffer.sniff(WebViewSniffRequest(
        sessionId: 'session-9', url: Uri.parse('https://alpha.example.test/')));
      final diagnostic = MethodChannelWebViewSniffer(channel: channel);
      await diagnostic.capturePage(WebViewPageRequest(
        sessionId: 'diag-9', url: Uri.parse('https://alpha.example.test/')));
      await diagnostic.dispose();
      final sub1 = sniffer.challengeRequired.listen(events.add);
      final sub2 = sniffer.challengeWindowClosed.listen(closed.add);
      addTearDown(() async {
        await sub1.cancel();
        await sub2.cancel();
      });
      await messenger.handlePlatformMessage(
        channel.name,
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('challengeRequired', <String, Object?>{
            'sessionId': 'session-9',
            'url': 'https://alpha.example.test/play/1',
          }),
        ),
        (_) {},
      );
      await messenger.handlePlatformMessage(
        channel.name,
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('challengeWindowClosed', <String, Object?>{
            'sessionId': 'session-9',
          }),
        ),
        (_) {},
      );
      await Future<void>.delayed(Duration.zero);
      expect(events, hasLength(1));
      expect(events.single.sessionId, 'session-9');
      expect(events.single.url.toString(), 'https://alpha.example.test/play/1');
      expect(closed, <String>['session-9']);
      expect(await sniffer.showChallengeWindow('session-9'), isTrue);
      await sniffer.hideChallengeWindow('session-9');
      await sniffer.cancelSession('session-9');
      pending.complete(null);
      await active;
      await sniffer.dispose();
      expect(
        calls.map((call) => call.method).toList(),
        <String>[
          'sniffMediaPage',
          'capturePage',
          'showChallengeWindow',
          'hideChallengeWindow',
          'cancelSession',
        ],
      );
    });
  });

  group('StreamRuleResolver WebView fallback', () {
    test('renders blocked rule stages through hidden capturePage fallback', () async {
      final rule = _compileRule(webview: true);
      final sniffer = _FakeSniffer(
        handler: (request) async => const WebViewSniffResult.found(
          mediaUrl: 'https://media.cdn.test/v/ep1.m3u8',
          mediaKind: StreamMediaKind.hls,
        ),
        pageHandler: (request) async {
          if (request.url.path == '/r1/search') {
            return WebViewPageResult.page(
              statusCode: 200,
              html: _searchBody,
              text: '',
              finalUrl: request.url,
            );
          }
          return WebViewPageResult.page(
              statusCode: 200,
            html: _chapterBody,
            text: '',
            finalUrl: request.url,
          );
        },
      );
      addTearDown(sniffer.dispose);
      FutureOr<StreamRuleHttpResult> responder(
        StreamRuleTransportRequest request,
      ) {
        if (request.uri.path == '/r1/search') {
          return StreamRuleHttpResult.failure(
            StreamFetchStatus.httpError,
            statusCode: 403,
          );
        }
        if (request.uri.path == '/r1/work/1') {
          return _ok('<html><body>Just a moment...</body></html>');
        }
        return _ok('<html><body></body></html>');
      }
      final result = await _resolve(
        rule,
        responder: responder,
        sniffer: sniffer,
      );
      expect(result.ok, isTrue, reason: 'status=${result.status}');
      expect(sniffer.pageRequests, hasLength(2));
      expect(
        sniffer.pageRequests.map((request) => request.url.path).toList(),
        <String>['/r1/search', '/r1/work/1'],
      );
      expect(sniffer.requests, hasLength(1));
      expect(
        result.lease!.consume().grant!.mediaUri.toString(),
        'https://media.cdn.test/v/ep1.m3u8',
      );
    });

    test('non-webview rule falls back to capturePage on 403 and 503 when WebView is available', () async {
      final rule = _compileRule(webview: false);
      final sniffer = _FakeSniffer(
        handler: (request) async => const WebViewSniffResult.found(
          mediaUrl: 'https://media.cdn.test/v/ep1.m3u8',
          mediaKind: StreamMediaKind.hls,
        ),
        pageHandler: (request) async {
          if (request.url.path == '/r1/search') {
            return WebViewPageResult.page(
              statusCode: 200,
              html: _searchBody,
              text: '',
              finalUrl: request.url,
            );
          }
          return WebViewPageResult.page(
              statusCode: 200,
            html: _chapterBody,
            text: '',
            finalUrl: request.url,
          );
        },
      );
      addTearDown(sniffer.dispose);
      FutureOr<StreamRuleHttpResult> responder(
        StreamRuleTransportRequest request,
      ) {
        if (request.uri.path == '/r1/search') {
          return const StreamRuleHttpResult.failure(
            StreamFetchStatus.httpError,
            statusCode: 403,
          );
        }
        if (request.uri.path == '/r1/work/1') {
          return const StreamRuleHttpResult.failure(
            StreamFetchStatus.httpError,
            statusCode: 503,
          );
        }
        return _ok('<html><body></body></html>');
      }
      final result = await _resolve(
        rule,
        responder: responder,
        sniffer: sniffer,
      );
      expect(result.ok, isTrue, reason: 'status=${result.status}');
      expect(
        sniffer.pageRequests.map((request) => request.url.path).toList(),
        <String>['/r1/search', '/r1/work/1'],
      );
      expect(sniffer.requests, hasLength(1));
      expect(
        result.lease!.consume().grant!.mediaUri.toString(),
        'https://media.cdn.test/v/ep1.m3u8',
      );
    });

    test(
      'maps site_blocked webview failure to siteBlocked status',
      () async {
        final rule = _compileRule(webview: true);
        final sniffer = _FakeSniffer(
          handler: (request) async => const WebViewSniffResult.error(
            errorCode: 'site_blocked',
          ),
        );
        addTearDown(sniffer.dispose);
        final result = await _resolve(
          rule,
          responder: _staticResponder(),
          sniffer: sniffer,
        );
        expect(result.ok, isFalse);
        expect(result.status, StreamRuleResolutionStatus.siteBlocked);
        expect(result.diagnosticCode, 'site_blocked');
      },
    );

    test(
      'maps site_blocked capture page failure to siteBlocked status',
      () async {
        final rule = _compileRule(webview: false);
        final sniffer = _FakeSniffer(
          pageHandler: (request) async =>
              const WebViewPageResult.error(errorCode: 'site_blocked'),
        );
        addTearDown(sniffer.dispose);
        final result = await _resolve(
          rule,
          responder: (request) => const StreamRuleHttpResult.failure(
            StreamFetchStatus.httpError,
            statusCode: 403,
          ),
          sniffer: sniffer,
        );
        expect(result.ok, isFalse);
        expect(result.status, StreamRuleResolutionStatus.siteBlocked);
        expect(result.diagnosticCode, 'site_blocked');
      },
    );

    test('falls back to sniffer only when static extraction finds no media', () async {
      final rule = _compileRule(webview: true);
      final sniffer = _FakeSniffer(
        handler: (request) async => const WebViewSniffResult.found(
          mediaUrl: 'https://media.cdn.test/v/ep1.m3u8',
          mediaKind: StreamMediaKind.hls,
          headers: <String, String>{
            'Referer': 'https://alpha.example.test/r1/play/1',
            'User-Agent': 'SniffUA/1.0',
          },
        ),
      );
      addTearDown(sniffer.dispose);
      final result = await _resolve(
        rule,
        responder: _staticResponder(),
        sniffer: sniffer,
      );
      expect(result.ok, isTrue, reason: 'status=${result.status}');
      expect(sniffer.requests, hasLength(1));
      expect(
        sniffer.requests.single.url.toString(),
        'https://alpha.example.test/r1/play/1',
      );
      expect(sniffer.requests.single.interactiveChallengeAllowed, isTrue);
      expect(
        sniffer.requests.single.headers['User-Agent'],
        'VelaFixture/1.0',
      );
      final grant = result.lease!.consume().grant!;
      expect(grant.mediaUri.toString(), 'https://media.cdn.test/v/ep1.m3u8');
      expect(grant.kind, StreamMediaKind.hls);
      expect(grant.headers['Referer'], 'https://alpha.example.test/r1/play/1');
      expect(grant.headers['User-Agent'], 'SniffUA/1.0');

      final staticRule = _compileRule(webview: false);
      final staticSniffer = _FakeSniffer(
        handler: (request) async => const WebViewSniffResult.error(
          errorCode: 'no_media',
        ),
      );
      addTearDown(staticSniffer.dispose);
      final staticResult = await _resolve(
        staticRule,
        responder: _staticResponder(
          playBody: '<video src="/media/static.mp4"></video>',
        ),
        sniffer: staticSniffer,
      );
      expect(staticResult.ok, isTrue);
      expect(staticSniffer.requests, isEmpty);
      expect(
        staticResult.lease!.consume().grant!.mediaUri.toString(),
        '$_baseUrl/media/static.mp4',
      );
    });

    test('forwards challenge events and waits for manual verification window', () async {
      final rule = _compileRule(webview: true);
      final sniffer = _FakeSniffer();
      final completer = Completer<WebViewSniffResult>();
      final events = <WebViewChallengeEvent>[];
      final shown = <String>[];
      sniffer.handler = (request) async {
        unawaited(
          Future<void>.microtask(() {
            sniffer.challengeController.add(
              WebViewChallengeEvent(
                sessionId: request.sessionId,
                url: request.url,
              ),
            );
          }),
        );
        return completer.future;
      };
      addTearDown(sniffer.dispose);
      final pending = _resolve(
        rule,
        responder: _staticResponder(),
        sniffer: sniffer,
        onChallenge: (event) async {
          events.add(event);
          await sniffer.showChallengeWindow(event.sessionId);
          shown.add(event.sessionId);
        },
      );
      await _waitFor(() => events.isNotEmpty);
      expect(events.single.sessionId, sniffer.requests.single.sessionId);
      expect(shown, <String>[events.single.sessionId]);
      completer.complete(
        const WebViewSniffResult.found(
          mediaUrl: 'https://media.cdn.test/v/after-challenge.mp4',
          mediaKind: StreamMediaKind.mp4,
        ),
      );
      final result = await pending;
      expect(result.ok, isTrue, reason: 'status=${result.status}');
      expect(
        result.lease!.consume().grant!.mediaUri.toString(),
        'https://media.cdn.test/v/after-challenge.mp4',
      );
    });

    test('challenge window close fails with structured code and cancels session', () async {
      final rule = _compileRule(webview: true);
      final sniffer = _FakeSniffer();
      final completer = Completer<WebViewSniffResult>();
      sniffer.handler = (request) async {
        unawaited(
          Future<void>.microtask(() {
            sniffer.closedController.add(request.sessionId);
          }),
        );
        return completer.future;
      };
      addTearDown(sniffer.dispose);
      final result = await _resolve(
        rule,
        responder: _staticResponder(),
        sniffer: sniffer,
      );
      expect(result.ok, isFalse);
      expect(result.status, StreamRuleResolutionStatus.cancelled);
      expect(result.diagnosticCode, 'challenge_window_closed');
      expect(sniffer.cancelled, contains(sniffer.requests.single.sessionId));
      completer.complete(
        const WebViewSniffResult.found(
          mediaUrl: 'https://media.cdn.test/v/late.mp4',
          mediaKind: StreamMediaKind.mp4,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(result.ok, isFalse);
    });

    test('cancellation and timeout send cancelSession and discard late results', () async {
      final rule = _compileRule(webview: true);

      final cancelSniffer = _FakeSniffer();
      final cancelCompleter = Completer<WebViewSniffResult>();
      cancelSniffer.handler = (request) => cancelCompleter.future;
      addTearDown(cancelSniffer.dispose);
      final cancellation = StreamRequestCancellation();
      final cancelFuture = _resolve(
        rule,
        responder: _staticResponder(),
        sniffer: cancelSniffer,
        cancellation: cancellation,
      );
      await _waitFor(() => cancelSniffer.requests.isNotEmpty);
      cancellation.cancel();
      final cancelled = await cancelFuture;
      expect(cancelled.status, StreamRuleResolutionStatus.cancelled);
      expect(
        cancelSniffer.cancelled,
        contains(cancelSniffer.requests.single.sessionId),
      );
      cancelCompleter.complete(
        const WebViewSniffResult.found(
          mediaUrl: 'https://media.cdn.test/v/late.mp4',
          mediaKind: StreamMediaKind.mp4,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(cancelled.ok, isFalse);

      final timeoutSniffer = _FakeSniffer();
      final timeoutCompleter = Completer<WebViewSniffResult>();
      timeoutSniffer.handler = (request) => timeoutCompleter.future;
      addTearDown(timeoutSniffer.dispose);
      final timedOut = await _resolve(
        rule,
        responder: _staticResponder(),
        sniffer: timeoutSniffer,
        webViewTimeout: const Duration(milliseconds: 30),
      );
      expect(timedOut.status, StreamRuleResolutionStatus.timeout);
      expect(
        timeoutSniffer.cancelled,
        contains(timeoutSniffer.requests.single.sessionId),
      );
      timeoutCompleter.complete(
        const WebViewSniffResult.found(
          mediaUrl: 'https://media.cdn.test/v/late-timeout.mp4',
          mediaKind: StreamMediaKind.mp4,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(timedOut.ok, isFalse);
    });

    test('runtime missing degrades gracefully without throwing', () async {
      final rule = _compileRule(webview: true);
      final sniffer = _FakeSniffer(
        handler: (request) async => const WebViewSniffResult.error(
          errorCode: 'webview_runtime_missing',
        ),
      );
      addTearDown(sniffer.dispose);
      final result = await _resolve(
        rule,
        responder: _staticResponder(),
        sniffer: sniffer,
      );
      expect(result.ok, isFalse);
      expect(result.status, StreamRuleResolutionStatus.browserFailure);
      expect(result.diagnosticCode, 'webview_runtime_missing');

      final noSniffer = await _resolve(
        rule,
        responder: _staticResponder(),
        sniffer: null,
      );
      expect(noSniffer.ok, isFalse);
      expect(noSniffer.status, StreamRuleResolutionStatus.noMedia);
      expect(noSniffer.diagnosticCode, isNull);
    });
  });

  group('StreamPlayRequest WebView wiring', () {
    test('probe and resolve accept requiresWebview rule and pass sniffed headers to lease', () async {
      final rule = _compileRule(webview: true);
      final sniffer = _FakeSniffer(
        handler: (request) async => const WebViewSniffResult.found(
          mediaUrl: 'https://media.cdn.test/v/ep1.m3u8',
          mediaKind: StreamMediaKind.hls,
          headers: <String, String>{
            'Referer': 'https://alpha.example.test/r1/play/1',
            'User-Agent': 'SniffUA/1.0',
          },
        ),
      );
      addTearDown(sniffer.dispose);
      final client = _FakeTransport(_staticResponder());
      final grants = <StreamMediaLeaseGrant>[];
      final handoffs = <StreamPlayOpenHandoff>[];
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: const StreamEpisodeQuery(
            aliases: <String>['Target Work'],
            seasonNumber: 1,
            kind: StreamEpisodeKind.episode,
            episodeNumber: 1,
          ),
          episode: LogicalEpisodeKey('series-target', 's01e01'),
          httpClient: client,
          webViewSniffer: sniffer,
          leaseFactory: (
            grant, {
            required StreamTransport transport,
            required StreamAddressPolicy addressPolicy,
            required StreamRequestCancellation cancellation,
          }) async {
            grants.add(grant);
            return StreamPlayIssuedLease(
              uri: Uri.parse('http://127.0.0.1:4555/session/media.m3u8'),
              release: () async {},
            );
          },
          open: (handoff) async {
            handoffs.add(handoff);
            return true;
          },
        ),
      );
      expect(result.outcome, StreamOpenOutcome.opened);
      expect(sniffer.requests, hasLength(1));
      expect(grants, hasLength(1));
      expect(grants.single.mediaUri.toString(), 'https://media.cdn.test/v/ep1.m3u8');
      expect(grants.single.headers['Referer'], 'https://alpha.example.test/r1/play/1');
      expect(grants.single.headers['User-Agent'], 'SniffUA/1.0');
      await handoffs.single.release();
    });

    test('sniffed video/mp4 with misleading audio extension opens lease', () async {
      final rule = _compileRule(webview: true);
      final sniffer = _FakeSniffer(
        handler: (request) async => const WebViewSniffResult.found(
          mediaUrl: 'https://media.cdn.test/v/episode.mp3',
          mediaKind: StreamMediaKind.mp4,
          headers: <String, String>{
            'Referer': 'https://alpha.example.test/r1/play/1',
            'User-Agent': 'SniffUA/1.0',
          },
        ),
      );
      addTearDown(sniffer.dispose);
      final client = _FakeTransport(_staticResponder());
      final grants = <StreamMediaLeaseGrant>[];
      final handoffs = <StreamPlayOpenHandoff>[];
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: const StreamEpisodeQuery(
            aliases: <String>['Target Work'],
            seasonNumber: 1,
            kind: StreamEpisodeKind.episode,
            episodeNumber: 1,
          ),
          episode: LogicalEpisodeKey('series-target', 's01e01'),
          httpClient: client,
          webViewSniffer: sniffer,
          leaseFactory: (
            grant, {
            required StreamTransport transport,
            required StreamAddressPolicy addressPolicy,
            required StreamRequestCancellation cancellation,
          }) async {
            grants.add(grant);
            return StreamPlayIssuedLease(
              uri: Uri.parse('http://127.0.0.1:4556/session/media.mp4'),
              release: () async {},
            );
          },
          open: (handoff) async {
            handoffs.add(handoff);
            return true;
          },
        ),
      );
      expect(result.outcome, StreamOpenOutcome.opened);
      expect(grants, hasLength(1));
      expect(
        grants.single.mediaUri.toString(),
        'https://media.cdn.test/v/episode.mp3',
      );
      expect(grants.single.kind, StreamMediaKind.mp4);
      await handoffs.single.release();
    });
  });

  group('WorkDetailView challenge prompt', () {
    WorkDetailViewModel model({WorkChallengeViewData? challenge}) =>
        WorkDetailViewModel(
          workId: 'bangumi:8',
          title: '测试作品',
          challenge: challenge,
          seasons: <WorkSeasonViewData>[
            WorkSeasonViewData(
              seasonKey: 's1',
              label: '第1季',
              chapters: <WorkChapterViewData>[
                WorkChapterViewData(
                  chapterKey: 'ep1',
                  title: '第1集',
                  sources: const <WorkPlaySourceViewData>[
                    WorkPlaySourceViewData(
                      sourceId: 'stream',
                      displayName: '在线来源',
                    ),
                  ],
                ),
              ],
            ),
          ],
        );

    testWidgets('shows manual verification prompt and opens challenge window', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1200, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var openCalls = 0;
      var cancelCalls = 0;
      final tokens = VelaVisualTokens.fromPreferences(
        const AppearancePreferences(reduceMotion: true),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(useMaterial3: true),
          home: VelaAppearanceScope(
            tokens: tokens,
            child: Scaffold(
              body: WorkDetailView(
                model: model(
                  challenge: const WorkChallengeViewData(
                    sessionId: 's1',
                    url: 'https://alpha.example.test/play/1',
                  ),
                ),
                onOpenChallengeWindow: () => openCalls += 1,
                onCancelChallenge: () => cancelCalls += 1,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('目标站点需要手动人机验证'), findsOneWidget);
      expect(
        find.byKey(
          const ValueKey<String>('work-detail-open-challenge-window'),
        ),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(
          const ValueKey<String>('work-detail-open-challenge-window'),
        ),
      );
      await tester.pump();
      expect(openCalls, 1);
      await tester.tap(
        find.byKey(
          const ValueKey<String>('work-detail-cancel-challenge'),
        ),
      );
      await tester.pump();
      expect(cancelCalls, 1);
    });

    testWidgets('hides challenge prompt when model challenge clears', (
      tester,
    ) async {
      final tokens = VelaVisualTokens.fromPreferences(
        const AppearancePreferences(reduceMotion: true),
      );
      Widget build(WorkChallengeViewData? challenge) => MaterialApp(
        theme: ThemeData(useMaterial3: true),
        home: VelaAppearanceScope(
          tokens: tokens,
          child: Scaffold(body: WorkDetailView(model: model(challenge: challenge))),
        ),
      );
      await tester.pumpWidget(
        build(
          const WorkChallengeViewData(
            sessionId: 's1',
            url: 'https://alpha.example.test/play/1',
          ),
        ),
      );
      await tester.pump();
      expect(find.text('目标站点需要手动人机验证'), findsOneWidget);
      await tester.pumpWidget(build(null));
      await tester.pump();
      expect(find.text('目标站点需要手动人机验证'), findsNothing);
    });
  });

  group('WebView prewarm and skipPageFetch', () {
    test('MethodChannelWebViewSniffer.prewarm invokes channel and fails open', () async {
      final calls = <String>[];
      const channel = MethodChannel('vela/test_webview_prewarm');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call.method);
            return true;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });
      final sniffer = MethodChannelWebViewSniffer(channel: channel);
      addTearDown(sniffer.dispose);

      await sniffer.prewarm();
      expect(calls, <String>['prewarm']);

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            throw PlatformException(code: 'unavailable');
          });
      await sniffer.prewarm();

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      await sniffer.prewarm();
    });

    test('requiresWebview skips static play GET even without a preloaded directory', () async {
      final rule = _compileRule(webview: true);
      final transport = _FakeTransport(_staticResponder());
      final sniffer = _FakeSniffer(
        handler: (request) async => const WebViewSniffResult.found(
          mediaUrl: 'https://media.cdn.test/v/direct-sniff.m3u8',
          mediaKind: StreamMediaKind.hls,
        ),
      );
      addTearDown(sniffer.dispose);
      final resolver = StreamRuleResolver(
        transport: transport,
        approvedHosts: const <String>{'alpha.example.test'},
        webViewSniffer: sniffer,
      );
      final result = await resolver.resolve(
        rule: rule,
        keyword: 'target',
        workMatchIndex: StreamRuleCallbackWorkMatchIndex((_) => 0),
        chapterSelection: const StreamRuleChapterSelection(
          roadIndex: 0,
          episodeIndex: 0,
        ),
      );
      expect(result.ok, isTrue);
      expect(
        transport.requests.where((r) => r.stage == StreamRuleStageKind.play),
        isEmpty,
      );
      expect(sniffer.requests, hasLength(1));
      expect(
        result.lease!.consume().grant!.mediaUri.toString(),
        'https://media.cdn.test/v/direct-sniff.m3u8',
      );
    });
  });

  group('WebView same-origin cookie and iframe depth diagnostics', () {
    test('safeWebViewResponseHeaders allows sanitized Cookie while outbound headers strip Cookie', () {
      const secretCookie = 'sid=alpha_123; cf_clearance=tok_xyz';
      final responseHeaders = safeWebViewResponseHeaders(<String, String>{
        'Referer': 'https://alpha.example.test/watch/1',
        'Cookie': secretCookie,
        'X-Ignored': 'nope',
      });
      expect(responseHeaders['Referer'], 'https://alpha.example.test/watch/1');
      expect(responseHeaders['Cookie'], secretCookie);
      expect(responseHeaders.containsKey('X-Ignored'), isFalse);

      final outboundHeaders = sanitizeWebViewSniffHeaders(<String, String>{
        'Referer': 'https://alpha.example.test/watch/1',
        'Cookie': secretCookie,
      });
      expect(outboundHeaders.containsKey('Cookie'), isFalse);

      final unsafeCookie = safeWebViewResponseHeaders(<String, String>{
        'Cookie': 'sid=bad\r\nX-Evil: 1',
      });
      expect(unsafeCookie.containsKey('Cookie'), isFalse);

      final oversizedCookie = safeWebViewResponseHeaders(<String, String>{
        'Cookie': 'a=${'x' * 5000}',
      });
      expect(oversizedCookie.containsKey('Cookie'), isFalse);

      const sniffResult = WebViewSniffResult.found(
        mediaUrl: 'https://media.cdn.test/v/cookie.m3u8',
        mediaKind: StreamMediaKind.hls,
        headers: <String, String>{'Cookie': secretCookie},
      );
      expect(sniffResult.toString(), isNot(contains(secretCookie)));
    });

    test('resolver forwards sniffed Cookie into lease grant and encodes iframe depth on timeout', () async {
      const secretCookie = 'sid=sniff_mem_only';
      final rule = _compileRule(webview: true);
      final transport = _FakeTransport(_staticResponder());
      final foundSniffer = _FakeSniffer(
        handler: (request) async => const WebViewSniffResult.found(
          mediaUrl: 'https://media.cdn.test/v/with-cookie.m3u8',
          mediaKind: StreamMediaKind.hls,
          headers: <String, String>{
            'Referer': 'https://alpha.example.test/play/ep1',
            'Cookie': secretCookie,
          },
        ),
      );
      addTearDown(foundSniffer.dispose);
      final resolver = StreamRuleResolver(
        transport: transport,
        approvedHosts: const <String>{'alpha.example.test'},
        webViewSniffer: foundSniffer,
      );
      final found = await resolver.resolve(
        rule: rule,
        keyword: 'target',
        workMatchIndex: StreamRuleCallbackWorkMatchIndex((_) => 0),
        chapterSelection: const StreamRuleChapterSelection(
          roadIndex: 0,
          episodeIndex: 0,
        ),
      );
      expect(found.ok, isTrue);
      final grant = found.lease!.consume().grant!;
      expect(grant.headers['Cookie'], secretCookie);
      expect(found.diagnosticCode, isNot(contains(secretCookie)));

      final timeoutSniffer = _FakeSniffer(
        handler: (request) async => const WebViewSniffResult.error(
          errorCode: 'timeout',
          iframeDepth: 3,
        ),
      );
      addTearDown(timeoutSniffer.dispose);
      final timeoutResolver = StreamRuleResolver(
        transport: transport,
        approvedHosts: const <String>{'alpha.example.test'},
        webViewSniffer: timeoutSniffer,
      );
      final timedOut = await timeoutResolver.resolve(
        rule: rule,
        keyword: 'target',
        workMatchIndex: StreamRuleCallbackWorkMatchIndex((_) => 0),
        chapterSelection: const StreamRuleChapterSelection(
          roadIndex: 0,
          episodeIndex: 0,
        ),
      );
      expect(timedOut.ok, isFalse);
      expect(timedOut.diagnosticCode, 'webview_timeout:iframe:3');
    });

    test('classifyWebViewMediaUrl accepts mknvideo/mkv/m4v/mov/webm/flv and rejects localhost', () {
      for (final url in const <String>[
        'https://cdn.example.test/video/1.mknvideo?token=abc',
        'https://cdn.example.test/video/1.mkv',
        'https://cdn.example.test/video/1.m4v',
        'https://cdn.example.test/video/1.mov',
        'https://cdn.example.test/video/1.webm',
        'https://cdn.example.test/video/1.flv',
      ]) {
        expect(
          classifyWebViewMediaUrl(url),
          StreamMediaKind.mp4,
          reason: url,
        );
      }
      expect(
        classifyWebViewMediaUrl(
          'https://cdn.example.test/stream/1',
          contentType: 'video/x-matroska',
        ),
        StreamMediaKind.mp4,
      );
      expect(
        classifyWebViewMediaUrl('https://localhost/video/1.mknvideo'),
        isNull,
      );
    });

    test('resolver falls back to WebView capturePage on GET 429/networkError but never on POST or hostNotAllowed', () async {
      final getRule = _compileRule(webview: false);
      var captureCalls = 0;
      final sniffer = _FakeSniffer(
        handler: (request) async => const WebViewSniffResult.found(
          mediaUrl: 'https://media.cdn.test/v/ok.m3u8',
          mediaKind: StreamMediaKind.hls,
        ),
        pageHandler: (request) async {
          captureCalls++;
          return WebViewPageResult.page(
            statusCode: 200,
            html: request.url.path == '/r1/search' ? _searchBody : _chapterBody,
            text: 'Target',
            finalUrl: request.url,
          );
        },
      );
      addTearDown(sniffer.dispose);

      final netErrTransport = _FakeTransport((request) async {
        if (request.stage == StreamRuleStageKind.search) {
          return const StreamRuleHttpResult.failure(
            StreamFetchStatus.tlsError,
          );
        }
        return _staticResponder()(request);
      });
      final netResolver = StreamRuleResolver(
        transport: netErrTransport,
        approvedHosts: const <String>{'alpha.example.test'},
        webViewSniffer: sniffer,
      );
      final netRes = await netResolver.resolve(
        rule: getRule,
        keyword: 'target',
        workMatchIndex: StreamRuleCallbackWorkMatchIndex((_) => 0),
        chapterSelection: const StreamRuleChapterSelection(
          roadIndex: 0,
          episodeIndex: 0,
        ),
      );
      expect(netRes.ok, isTrue);
      expect(netErrTransport.requests.map((r) => r.stage), [StreamRuleStageKind.search]);
      expect(sniffer.pageRequests.map((r) => r.url.path), ['/r1/search', '/r1/work/1', '/r1/play/1']);
      expect(sniffer.requests.single.url.path, '/r1/play/1');
      expect(captureCalls, 3);

      final blockedHostTransport = _FakeTransport((request) async {
        if (request.stage == StreamRuleStageKind.search) {
          return const StreamRuleHttpResult.failure(
            StreamFetchStatus.hostNotAllowed,
          );
        }
        return _staticResponder()(request);
      });
      final blockedHostRes = await StreamRuleResolver(
        transport: blockedHostTransport,
        approvedHosts: const <String>{'alpha.example.test'},
        webViewSniffer: sniffer,
      ).resolve(
        rule: getRule,
        keyword: 'target',
        workMatchIndex: StreamRuleCallbackWorkMatchIndex((_) => 0),
        chapterSelection: const StreamRuleChapterSelection(
          roadIndex: 0,
          episodeIndex: 0,
        ),
      );
      expect(blockedHostRes.ok, isFalse);
      expect(captureCalls, 3);
    });
  });
}
