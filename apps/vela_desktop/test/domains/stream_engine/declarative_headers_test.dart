import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';

import '../../stream_k1_v112_test.dart' show imported, rule, origin;

void main() {
  test('control headers fail even before storage', () {
    for (final name in [
      'Keep-Alive',
      'X-Host',
      'X-Access-Key',
      'X-T-o-k-e-n',
      'X-Session',
      'WWW-Authenticate',
    ]) {
      expect(
        StreamRuleSafety.isForbiddenHeaderName(name),
        isTrue,
        reason: name,
      );
    }
  });
  test('compiler binds root referer to rule origin', () {
    for (final alias in ['Referer', 'REFERER', 're_ferer']) {
      expect(
        StreamRuleSafety.snapshotRejectionCode({
          ...rule(),
          alias: 'https://other.invalid/',
        }),
        'unsafe_referer',
      );
    }
    expect(
      imported({...rule(), 'referer': 'https://other.invalid/'}).compiled,
      isNull,
    );
    expect(
      imported({...rule(), 'referer': '$origin/watch'}).compiled,
      isNotNull,
    );
  });

  final base = Uri.parse(origin);
  String? check(Object? headers, {bool expanded = false}) =>
      StreamRuleSafety.declarativeHeaderRejectionCode(
        headers,
        ruleBaseUri: base,
        expanded: expanded,
      );
  test('standard and contextual business names have separate boundaries', () {
    for (final key in [
      'Accept',
      'Accept-Language',
      'Content-Type',
      'User-Agent',
    ]) {
      expect(StreamRuleSafety.canStoreHeader(key, 'fixture'), isTrue);
    }
    for (final key in [
      'X-Bangumi-App',
      'x-Client',
      'X-Client-Version',
      'X-Platform',
      'X-Video',
      'X-Number',
      'X-Unknown',
    ]) {
      expect(StreamRuleSafety.canStoreHeader(key, 'fixture'), isFalse);
      expect(check({key: 'fixture'}), isNull, reason: key);
    }
    expect(check({'X-Video': 'v+2'}), isNull);
    expect(check({'X-Bangumi-App': 'v+2'}), 'invalid_header');
    expect(check({'X-Bangumi-App': 'a' * 65}), 'invalid_header');
    expect(check({'X-${'g' * 62}': 'g' * 512}), isNull);
    expect(check({for (var i = 0; i < 24; i++) 'X-$i': 'v'}), isNull);
    expect(
      check({for (var i = 0; i < 25; i++) 'X-$i': 'v'}),
      'too_many_headers',
    );
    for (final raw in [
      null,
      <String>[],
      {'Accept': 1},
      {1: 'v'},
      {'Accept': 'v', 'accept': 'v'},
      {'Accept': 'a' * 513},
    ]) {
      expect(check(raw), 'invalid_header');
    }
  });
  test('forbidden names, obfuscated credentials, encoded injection', () {
    for (final key in [
      'Cookie',
      'Set-Cookie',
      'Authorization',
      'Proxy-Authorization',
      'Proxy-Authenticate',
      'WWW-Authenticate',
      'APIKey',
      'API-Key',
      'X-API-Key',
      'Host',
      'Connection',
      'Keep-Alive',
      'Proxy-Connection',
      'Transfer-Encoding',
      'TE',
      'Trailer',
      'Upgrade',
      'Content-Length',
      'Content-Range',
      'Range',
      'If-Range',
      'Expect',
      'Forwarded',
      'Via',
      'X-Real-IP',
      'Client-IP',
      'True-Client-IP',
      'CF-Connecting-IP',
      'X-Original-URL',
      'X-Rewrite-URL',
      'X-HTTP-Method-Override',
      'Proxy-Test',
      'Sec-Fetch',
      'X-Forwarded-For',
      'X-',
      'X--A',
      'X-A-',
      'X-Secret',
      'X-API_Key',
      'X-a-p-I-KEY',
      'X-Session-Id',
      'X-private-Key',
      'X-authentication',
      'X-csrf',
      'X-Rewrite-Url',
      'X-Sec-Fetch',
      ' X-Client',
      'X-Client ',
      'Origin',
      'X-${'g' * 63}',
    ]) {
      expect(check({key: 'ok'}), isNotNull, reason: key);
    }
    for (final value in [
      '',
      ' ',
      'a\r\nb',
      '\x00',
      'a\\b',
      '\x7f',
      '%0d%0a',
      '%250A',
      '%5c',
      '%ZZ',
      '%FF',
      'Bearer a',
      'Token a',
      'Basic a',
      'Digest a',
      'session=x',
      'token',
      'X-Auth-Token',
      'private_key=1',
      'sig=x',
      '%74oken%3Dx',
      'x?token=v',
      'api-key:x',
      'eyJaaa.bbb.ccc',
      '-----BEGIN PRIVATE KEY-----',
      'javascript:foo',
      'aB2cD3eF4gH5iJ6k',
      '0123456789abcdef0123456789abcdef',
    ]) {
      expect(
        check({'X-Video': value}, expanded: true),
        isNotNull,
        reason: value,
      );
    }
  });
  test('Referer is bound before and after expansion', () {
    for (final value in [
      origin,
      '$origin/',
      'https://EXAMPLE.invalid:443/page',
      '{baseURL}/watch/{vid}',
      '{baseUrl}/',
    ]) {
      expect(check({'Referer': value}), isNull, reason: value);
    }
    for (final value in [
      'https://{vid}/',
      '{baseUrl}.evil.invalid',
      '$origin:8443/',
      'http://example.invalid/',
      'https://user@example.invalid/',
      '$origin/path?',
      '$origin/#',
      '$origin/%2f%2f',
      '$origin/%252f',
      'https://example.invalid./',
    ]) {
      expect(check({'Referer': value}), isNotNull, reason: value);
    }
    for (final host in [
      '127.1',
      '8.8.8.8',
      '[::1]',
      'localhost',
      'host.internal',
      'local.test.',
    ]) {
      final url = 'https://$host/';
      expect(
        StreamRuleSafety.canStoreHeader(
          'Referer',
          url,
          ruleBaseUri: Uri.parse(url),
        ),
        isFalse,
      );
    }
    expect(check({'Referer': '{baseUrl}/'}, expanded: true), 'unsafe_referer');
    expect(check({'Referer': '$origin/42'}, expanded: true), isNull);
    expect(
      check({'Referer': 'https://other.invalid/'}, expanded: true),
      'unsafe_referer',
    );
  });
  test(
    'rules, histories and nested requests do not redefine trusted origins',
    () {
      const other = 'https://other.invalid';
      Map<String, Object?> row(String site, String ref) => {
        'document': {
          'schema': 'vela.stream_rule.v1',
          'rule': {
            'baseURL': site,
            'request': {
              'baseUrl': other,
              'headers': {'Referer': ref},
            },
          },
        },
      };
      expect(
        StreamRuleSafety.snapshotRejectionCode({
          'rules': [
            {
              ...row(origin, origin),
              'history': [row(other, other)],
            },
          ],
        }),
        isNull,
      );
      expect(
        StreamRuleSafety.snapshotRejectionCode({
          'rules': [
            {
              ...row(origin, origin),
              'history': [row(other, origin)],
            },
          ],
        }),
        'unsafe_referer',
      );
      expect(
        StreamRuleSafety.containsUnsafeContent(row(origin, other)),
        isTrue,
      );
      expect(
        StreamRuleSafety.rejectionCode({
          'headers': {'X-Unknown': 'ok'},
        }),
        isNull,
      );
    },
  );
}
