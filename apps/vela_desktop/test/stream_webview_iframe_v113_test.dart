import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_rules/resolution/media_extractor.dart';
import 'package:vela_desktop/src/media/stream_rules/resolution/webview_bridge.dart';
import 'package:vela_desktop/src/media/webview_media_sniffer.dart';

import 'stream_f1_v112_test.dart' show source;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('test/iframe');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final url = Uri.parse('https://one.example.invalid/play');
  for (final code in ['webview_iframe_failed', 'timeout', 'site_blocked', 'challenge_detected', 'navigation_failed', 'challenge_window_closed']) {
    for (final depth in [0, 2, 3, 99]) {
      test('$code depth $depth on sniff and capture', () async {
        messenger.setMockMethodCallHandler(channel, (_) async => {
          'status': 'error', 'errorCode': code, 'iframeDepth': depth,
        });
        final browser = MethodChannelWebViewSniffer(channel: channel);
        addTearDown(browser.dispose);
        final cancel = StreamRequestCancellation();
        final bridge = ResolutionWebViewBridge(
          rule: source('one', web: true), cancel: cancel, excludedMediaUrls: {},
          mediaValidator: MediaValidator({url.host}, {}), webViewSniffer: browser,
          webViewTimeout: const Duration(seconds: 1), onWebViewChallengeRequired: null,
        );
        final sniff = await bridge.sniffWebView(url);
        final page = await captureStreamRulePage(
          sniffer: browser, url: url, approvedHosts: {url.host}, preferText: false,
          headers: {}, timeout: const Duration(seconds: 1), cancel: cancel, sessionId: 'capture',
        );
        final base = code == 'timeout' ? 'webview_timeout' : code;
        final expected = depth > 3 ? base : '$base:iframe:$depth';
        expect(sniff.failure?.diagnosticCode, expected);
        expect(page.diagnosticCode, expected);
      });
    }
  }
}
