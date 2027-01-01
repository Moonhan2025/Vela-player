import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/stream_rules/resolution/media_extractor.dart';
import 'package:vela_desktop/src/media/stream_rules/resolution/webview_bridge.dart'
    show ResolutionWebViewBridge;
import 'package:vela_desktop/src/media/webview_media_sniffer.dart';

import '../../stream_play_request_test.dart' show fixtureCompile, fixtureRulePayload;
import '../../stream_startup_speedup_s1_test.dart' show Sniffer;

class _Pending extends Sniffer {
  final replies = <void Function(String)>[];
  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest request) {
    started.add(request.sessionId);
    final reply = Completer<WebViewSniffResult>();
    replies.add((tag) => reply.complete(WebViewSniffResult.found(
      mediaUrl: 'https://alpha.example.test/$tag.mp4', mediaKind: StreamMediaKind.mp4,
    )));
    return reply.future;
  }

  @override
  Future<WebViewPageResult> capturePage(WebViewPageRequest request) {
    started.add(request.sessionId);
    final reply = Completer<WebViewPageResult>();
    replies.add((tag) => reply.complete(WebViewPageResult.page(html: tag, text: tag)));
    return reply.future;
  }
}

void main() {
  final url = Uri.parse('https://alpha.example.test/play');
  final prefix = 'a' * 48;
  for (final page in [false, true]) {
    test('native session identity and cancellation (page=$page)', () async {
      final host = _Pending();
      Future<Object?> start(String id, StreamRequestCancellation cancel) async {
        final rule = fixtureCompile(fixtureRulePayload(
          name: 'fixture', extra: {'id': id, 'useWebview': true},
        ));
        expect(rule.document.id, id);
        const timeout = Duration(seconds: 5);
        if (page) {
          final result = await captureStreamRulePage(
            sniffer: host, url: url, approvedHosts: {url.host}, preferText: false,
            headers: {}, timeout: timeout, cancel: cancel,
            sessionId: nextPageCaptureSessionId(rule),
          );
          return result.status ?? result.response?.bodyText;
        }
        final result = await ResolutionWebViewBridge(
          rule: rule, cancel: cancel, excludedMediaUrls: {},
          mediaValidator: MediaValidator({url.host}, {}), webViewSniffer: host,
          webViewTimeout: timeout, onWebViewChallengeRequired: null,
        ).sniffWebView(url);
        return result.failure?.status ?? result.candidate?.uri.path;
      }

      for (final id in ['a.b', 'a..b', 'a...b', 'a' * 46 + '..', 'a' * 47 + '..',
        prefix + 'x' * 32]) {
        final cancel = StreamRequestCancellation();
        final old = start(id, cancel);
        final live = start(id == 'a..b' ? 'a__b' : '$prefix-y', StreamRequestCancellation());
        final n = host.started.length;
        final owner = host.started[n - 2];
        cancel.cancel();
        expect(await old, StreamRuleResolutionStatus.cancelled);
        expect(host.cancelled, [owner]);
        host.replies[n - 2]('late');
        host.replies.last('current');
        expect(await live, page ? 'current' : '/current.mp4');
        expect(host.cancelled, [owner]);
        host.cancelled.clear();
      }
      expect(host.started.toSet(), hasLength(12));
      for (final id in host.started) {
        expect(id, matches(RegExp(r'^[a-zA-Z0-9._-]{1,128}$')));
        expect(id, isNot(contains('..')));
        expect(id, startsWith(page ? 'vp-' : 'vw-'));
      }
    });
  }
}
