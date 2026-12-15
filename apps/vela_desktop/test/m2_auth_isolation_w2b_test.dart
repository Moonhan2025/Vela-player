import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/remote/auth/playback_auth_session.dart';
import 'package:vela_desktop/src/media/remote/auth/safe_redirect_guard.dart';
import 'package:vela_desktop/src/storage/credentials/memory_credential_store.dart';

void main() {
  final secret = 'a:/?&+${base64Url.encode(List.generate(24, (_) => Random.secure().nextInt(256)))}';
  final basic = base64Encode(utf8.encode('user:$secret'));
  final forms = [secret, basic, Uri.encodeComponent(secret)];
  final headers = {'Authorization': 'Basic $basic', 'X-Emby-Token': secret,
    'X-MediaBrowser-Token': secret, 'Cookie': 'id=$secret'};
  final uri = Uri.parse('https://example.invalid/watch.mkv');
  void clean(Object? value) {
    expect(forms.where(value.toString().contains).length, 0);
  }

  test('1.2.6 null inherits A, application always overwrites with empty headers', () {
    final a = mk.Media('$uri', httpHeaders: headers);
    final control = mk.Media('$uri');
    expect(identical(control.httpHeaders, a.httpHeaders), isTrue);
    final anonymous = PlaybackAuthSession.isolatedMedia('$uri', Duration.zero);
    expect(anonymous.httpHeaders, isEmpty);
    expect(mk.Media('$uri').httpHeaders, isEmpty);
    clean(mk.Media.cache[anonymous.uri]);
    clean(anonymous);
  });

  test('short credentials may coincide with URL syntax, hosts, ports or filenames', () {
    const basicShort = {'Authorization': 'Basic dTpw'};
    expect(SafeRedirectGuard.accepts(
        Uri.parse('https://nas/film-dTpw.mkv'), basicShort), isTrue);
    const digit = {'Authorization': 'Basic dTox'};
    expect(SafeRedirectGuard.accepts(
        Uri.parse('https://nas/play?season=1&position=25'), digit), isTrue);
    for (final query in ['x=1', 'season=1&x=1', 'x=%2531', 'token=1',
        'season=1&x=dTox', 'season=1&seasonKey=1']) {
      expect(SafeRedirectGuard.accepts(
          Uri.parse('https://nas/play?$query'), digit), isFalse);
    }
    final target = Uri.parse('http://nas:1234/episode.mkv?position=15');
    for (final short in ['p', 'nas', '1234', 'mkv', 'episode']) {
      final encoded = base64Encode(utf8.encode('user:$short'));
      for (final auth in [
        {'Authorization': 'Basic $encoded'},
        {'Authorization': 'Bearer $short'},
        {'X-Emby-Token': short},
      ]) {
        expect(SafeRedirectGuard.accepts(target, auth), isTrue);
        expect(SafeRedirectGuard.accepts(Uri.parse('$target&x=$short'), auth), isFalse);
        expect(SafeRedirectGuard.accepts(Uri.parse('$target&token=1'), auth), isFalse);
      }
    }
    expect(SafeRedirectGuard.accepts(Uri.parse('$target&x=%2570'),
        {'Authorization': 'Bearer p'}), isFalse);
    final special = base64Encode(utf8.encode('user:p&q'));
    expect(SafeRedirectGuard.accepts(Uri.parse('$target&x=p%2526q'),
        {'Authorization': 'Basic $special'}), isFalse);
    expect(SafeRedirectGuard.accepts(Uri.parse('$target&x=dTpw'),
        {'Authorization': 'Basic dTpw'}), isFalse);
    expect(SafeRedirectGuard.accepts(Uri.parse('https://nas/files/longpass.mkv'),
        {'Authorization': 'Bearer longpass'}), isFalse);
  });

  test('forbid credentials, disguised keys, controls, unsafe schemes and downgrade', () async {
    for (final raw in ['https://user:pass@example.invalid/', '$uri?api_key=a',
      '$uri?x-Emby-Token=a', '$uri?%2574oken=any', '$uri?PASSWORD=a',
      '$uri#anything', 'file:///remote', '$uri/%0A', '$uri?x=$basic',
      '$uri?x=${forms.last}']) {
      expect(SafeRedirectGuard.accepts(Uri.parse(raw), headers), isFalse);
    }
    expect(SafeRedirectGuard.accepts(uri, {'X': 'foo\r\nInjected: a'}), isFalse);
    final guard = SafeRedirectGuard(MockClient((request) async {
      expect(request.url, uri);
      return http.Response('', 302, headers: {'location': 'http://example.invalid/'});
    }));
    final result = await guard.preflight(uri, headers: headers, allowPublicRedirect: true);
    expect(result.report.status, ConnectionStatus.redirectedCrossOrigin);
    expect(result.target, isNull);
    for (final value in forms) {
      final raw = '$uri?token=$value';
      expect(() => PlaybackAuthSession.safeUri(MediaOpenRequest(uri: raw, headers: headers)),
          throwsStateError);
      clean(PlaybackAuthSession.safeUri(MediaOpenRequest(uri: raw)));
    }
  });

  for (final code in [301, 302, 303, 307, 308]) {
    test('$code origin includes scheme host port and anonymous is sticky', () async {
      var calls = 0;
      final guard = SafeRedirectGuard(MockClient((request) async {
        expect(request.followRedirects, isFalse);
        for (final key in headers.keys) {
          expect(request.headers.containsKey(key), calls < 2);
        }
        calls++;
        if (calls == 4) {
          return http.Response('movie', 206, headers: {'content-type': 'video/mp4'});
        }
        return http.Response('', code, headers: {
          'location': switch (calls) {
            1 => 'https://EXAMPLE.invalid:443/same',
            2 => 'https://example.invalid:8443/public',
            _ => 'https://example.invalid/return',
          },
        });
      }));
      final result = await guard.preflight(uri, headers: headers, allowPublicRedirect: true);
      expect(result.report.ok, isTrue);
      expect(result.anonymous, isTrue);
      expect(calls, 4);
      clean([result.target, result.report.safeMessage]);
    });
  }

  for (final status in [401, 403, 500, 200]) {
    test('cross-origin cannot prove public access ($status)', () async {
      var probes = 0;
      final guard = SafeRedirectGuard(MockClient((request) async {
        if (request.url == uri) {
          return http.Response('', 302, headers: {'location': 'https://other.invalid/file'});
        }
        expect(headers.keys.any(request.headers.containsKey), isFalse);
        probes++;
        return http.Response(secret, status, headers: {'content-type': 'text/html'});
      }));
      for (final allow in [false, true]) {
        final result = await guard.preflight(uri, headers: headers, allowPublicRedirect: allow);
        expect(result.report.status, ConnectionStatus.redirectedCrossOrigin);
        expect(result.target, isNull);
        clean([result, result.target, result.report.safeMessage]);
      }
      expect(probes, 1);
    });
  }

  test('no secret-bearing Location leaves the guard, no seventh request', () async {
    for (final value in [...forms, null]) {
      var calls = 0;
      final guard = SafeRedirectGuard(MockClient((request) async {
        calls++;
        return http.Response('', 302, headers: {
          'location': value == null ? '/hop$calls' : 'https://other.invalid/file?token=$value',
        });
      }));
      final result = await guard.preflight(uri, headers: headers, allowPublicRedirect: true);
      expect(result.report.ok, isFalse);
      expect(result.target, isNull);
      expect(calls, value == null ? 6 : 1);
      clean([result.target, result.report.safeMessage]);
    }
  });

  test('a loop terminates before repeating a request', () async {
    var calls = 0;
    final guard = SafeRedirectGuard(MockClient((request) async {
      calls++;
      return http.Response('', 302, headers: {'location': uri.toString()});
    }));
    expect((await guard.preflight(uri, headers: headers)).report.status,
        ConnectionStatus.protocolError);
    expect(calls, 1);
  });

  test('log labels and echoed credentials cannot enter raw diagnostics', () {
    final auth = PlaybackAuthSession();
    for (final value in forms) {
      for (final field in [...headers.keys, 'http-header-fields', 'password', 'api_key']) {
        expect(auth.log('ffmpeg', '$field: $value'), isNull);
        expect(auth.log('$field: $value', 'failed'), isNull);
      }
    }
  });

  test('classify within CredentialStore, wipe borrowed bytes and never echo errors', () async {
    final store = MemoryCredentialStore();
    final bytes = Uint8List.fromList(utf8.encode(secret));
    await store.write('vault:1', bytes);
    bytes.fillRange(0, bytes.length, 0);
    final detail = '${forms.join(' ')} /private/account';
    for (final entry in <Object, ConnectionStatus>{
      SocketException(detail): ConnectionStatus.unreachable,
      HandshakeException(detail): ConnectionStatus.tlsError,
      TimeoutException(detail): ConnectionStatus.timeout,
      http.ClientException(detail): ConnectionStatus.unreachable,
      FormatException(detail): ConnectionStatus.protocolError,
      StateError(detail): ConnectionStatus.unknown,
    }.entries) {
      late Uint8List borrowed;
      final report = await store.withSecret('vault:1', (bytes) {
        borrowed = bytes;
        return safeConnectionReport(() async => throw entry.key);
      });
      expect(report.status, entry.value);
      expect(borrowed, everyElement(0));
      expect(report.safeMessage.contains('/private'), isFalse);
      clean([report, report.safeMessage, report.serverName, report.serverVersion]);
    }
    await store.delete('vault:1');
  });
}
