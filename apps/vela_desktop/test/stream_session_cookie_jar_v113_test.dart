import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/stream_session_cookie_jar.dart';
import 'package:vela_desktop/src/media/webview_media_sniffer.dart';
import 'package:vela_desktop/src/quality/windows_proxy_resolver.dart';

final url = Uri.parse('https://www.example.com/play');
StreamSessionScope scope([int i = 0, String route = 'direct']) => (
  ruleId: 'r$i', ruleRevision: 'one', origin: url.origin, routeKey: route == 'direct' ? ResolvedProxy.direct.routeKey : route, networkRevision: 1,
);
StreamSessionCookie cookie(String domain, {String value = 'privateValue', DateTime? expires}) =>
    StreamSessionCookie(name: 'cf_clearance', value: value, path: '/play',
        domain: domain, secure: true, httpOnly: true, expiresAt: expires);

void main() {
  var now = Duration.zero;
  late StreamSessionCookieJar jar;
  setUp(() {
    now = Duration.zero;
    jar = StreamSessionCookieJar(monotonicNow: () => now);
  });
  bool save(StreamSessionCookie c, {int i = 0, String ua = 'privateUA'}) =>
      jar.store(scope(i), verifiedUri: url, cookies: [c], userAgent: ua);

  test('parent extraction, exact scoped send, path boundary and no printable secrets', () {
    final c = cookie('.example.com');
    expect(save(c), isTrue);
    final headers = jar.headersFor(scope(), url.resolve('/play/1'));
    expect(headers['Cookie'], 'cf_clearance=privateValue');
    expect(headers['User-Agent'], 'privateUA');
    expect('$jar $c $headers', isNot(contains('private')));
    for (final target in ['/player', '/', 'https://example.com/play', 'https://other.example.com/play',
        'https://www.example.com:8443/play', 'http://www.example.com/play']) {
      expect(jar.headersFor(scope(), url.resolve(target)), isEmpty);
    }
    expect(jar.headersFor(scope(0, 'other'), url), isEmpty);
    expect(jar.headersFor(scope(1), url), isEmpty);
    expect(save(cookie(url.host)), isTrue);
  });

  test('P1-07 conservative parent suffixes', () {
    for (final parent in ['k12.ca.us', 'unknown.multi.test', 'uk.com', 'example.tv', 'example.com.cn', 'example.co.uk']) {
      final base = Uri.https('www.$parent', '/play');
      final key = (ruleId: 'r', ruleRevision: 'a', origin: base.origin, routeKey: 'x', networkRevision: 1);
      expect(jar.store(key, verifiedUri: base, cookies: [cookie('.$parent')], userAgent: 'agent'),
          const {'example.co.uk', 'example.tv', 'example.com.cn'}.contains(parent));
    }
  });

  test('reject ambiguous, unrelated and public suffix domains', () {
    for (final domain in ['.com', '.co.uk', '.com.cn', '.com.hk', '.com.tw', '.ne.jp',
        '.co.jp', '.org.cn', '.net.cn', '.uk.com', '.example.com', '.github.io', '.example.com.', '..example.com', 'sibling.example.com']) {
      final base = Uri.https(domain.startsWith('.') && !domain.endsWith('.') && !domain.startsWith('..')
          ? 'www.test$domain' : url.host, '/play');
      final key = (ruleId: 'r', ruleRevision: 'a', origin: base.origin, routeKey: 'x', networkRevision: 1);
      expect(jar.store(key, verifiedUri: base, cookies: [cookie(domain)], userAgent: 'agent'), isFalse, reason: domain);
    }
  });

  test('absolute monotonic expiry and versioned late 403', () {
    expect(save(cookie(url.host)), isTrue);
    final old = jar.versionFor(scope());
    expect(save(cookie(url.host)), isTrue);
    jar.invalidate(scope(), version: old);
    now = const Duration(minutes: 9, seconds: 59);
    expect(jar.headersFor(scope(), url), isNotEmpty);
    now = const Duration(minutes: 10);
    expect(jar.headersFor(scope(), url), isEmpty);
    expect(save(cookie(url.host)), isTrue);
    jar.invalidate(scope(), version: jar.versionFor(scope()));
    expect(jar.headersFor(scope(), url), isEmpty);
  });

  test('rule, revision, network and port remain separate, reset prevents reuse', () {
    expect(save(cookie(url.host)), isTrue);
    final key = scope();
    for (final other in [
      (ruleId: key.ruleId, ruleRevision: 'two', origin: key.origin,
        routeKey: key.routeKey, networkRevision: key.networkRevision),
      (ruleId: key.ruleId, ruleRevision: key.ruleRevision, origin: key.origin,
        routeKey: key.routeKey, networkRevision: 2),
    ]) {
      expect(jar.headersFor(other, url), isEmpty);
    }
    expect(jar.store(key, verifiedUri: url.replace(port: 444),
        cookies: [cookie(url.host)], userAgent: 'agent'), isFalse);
    expect(StreamSessionCookieJar().headersFor(key, url), isEmpty);
    jar.clear();
    expect(jar.headersFor(key, url), isEmpty);
  });

  test('UTF-8 limits include cookie name, equals and separators', () {
    expect(save(cookie(url.host, value: 'x' * (4096 - 'cf_clearance='.length)), ua: 'a' * 1024), isTrue);
    expect(save(cookie(url.host, value: 'x' * (4097 - 'cf_clearance='.length))), isFalse);
    expect(save(cookie(url.host, value: 'é' * 2048)), isFalse);
    expect(save(cookie(url.host, value: 'x\\u0000')), isFalse);
  });

  test('bounded LRU, rejection, expiry and shutdown', () {
    for (final v in ['x\u0000', 'a;b', 'a\r\nb', 'x' * 4096]) {
      expect(save(cookie(url.host, value: v)), isFalse);
    }
    expect(save(cookie(url.host, expires: DateTime.utc(2000))), isFalse);
    expect(save(cookie(url.host), ua: 'é' * 513), isFalse);
    expect(save(cookie(url.host), ua: 'a\nb'), isFalse);
    expect(jar.store(scope(), verifiedUri: url, userAgent: 'ua',
        cookies: List.filled(33, cookie(url.host))), isFalse);
    for (var i = 0; i < 16; i++) {
      expect(save(cookie(url.host), i: i), isTrue);
    }
    expect(jar.headersFor(scope(), url), isNotEmpty);
    expect(save(cookie(url.host), i: 16), isTrue);
    expect(jar.headersFor(scope(1), url), isEmpty);
    jar.invalidateRule('r0');
    expect(jar.headersFor(scope(), url), isEmpty);
    jar.dispose();
    expect(save(cookie(url.host)), isFalse);
  });

  testWidgets('explicit verification stores only current result, no late refill', (tester) async {
    const channel = MethodChannel('test/verify');
    final browser = MethodChannelWebViewSniffer(channel: channel);
    addTearDown(browser.dispose);
    var late = false;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'capturePage');
      expect(call.arguments['mode'], 'manual_verify');
      expect(call.arguments['proxyMode'], 'direct');
      if (late) jar.invalidate(scope());
      return {
        'status': 'verified', 'userAgent': 'privateUA',
        'cookies': [
          {'name': 'a', 'value': 'privateValue', 'domain': '.example.com', 'path': '/play',
           'secure': true, 'httpOnly': true},
        ],
      };
    });
    Future<bool> verify() => browser.manualVerify(sessionId: 'manual', baseUrl: url,
        scope: scope(), jar: jar, route: ResolvedProxy.direct);
    expect(await browser.manualVerify(sessionId: 'manual', baseUrl: url,
        scope: scope(0, 'other'), jar: jar, route: ResolvedProxy.direct), isFalse);
    expect(await verify(), isTrue);
    expect(jar.headersFor(scope(), url), isNotEmpty);
    late = true;
    expect(await verify(), isFalse);
    expect(jar.headersFor(scope(), url), isEmpty);
  });
}
