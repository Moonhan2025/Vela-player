import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/release_update_check.dart';
import 'package:vela_desktop/src/quality/windows_proxy_resolver.dart';

const String _htmlUrl =
    'https://github.com/Moonhan2025/Vela-player/releases/tag/v0.6.1';

Map<String, Object?> _release(
  String tag, {
  bool draft = false,
  bool? prerelease,
  List<Map<String, Object?>> assets = const [],
  String url = _htmlUrl,
}) {
  return <String, Object?>{
    'tag_name': tag,
    'name': tag,
    'draft': draft,
    'prerelease': prerelease ?? tag.contains('-'),
    'html_url': url,
    'assets': assets,
  };
}

ReleaseUpdateChecker _checker(
  Object? payload, {
  int statusCode = 200,
  String currentVersion = '0.6.0-dev.1',
}) {
  final client = MockClient((http.Request request) async {
    expect(request.url.host, 'api.github.com');
    expect(request.url.path, '/repos/Moonhan2025/Vela-player/releases');
    expect(request.url.queryParameters['per_page'], '10');
    final body = payload is String ? payload : jsonEncode(payload);
    return http.Response(
      body,
      statusCode,
      headers: <String, String>{
        'content-type': 'application/json; charset=utf-8',
      },
    );
  });
  addTearDown(client.close);
  return ReleaseUpdateChecker(client: client, currentVersion: currentVersion);
}

void main() {
  test(
    'failed official background lookup recovers through configured mirror',
    () async {
      final seen = <Uri>[];
      final checker = ReleaseUpdateChecker(
        currentVersion: '0.6.0',
        sources: () => DownloadSourcePreferences(
          customMirrorPrefix: 'https://edge.example.org/',
        ),
        client: MockClient((request) async {
          seen.add(request.url);
          if (request.url.host == 'api.github.com') {
            throw http.ClientException('offline');
          }
          return http.Response(jsonEncode([_release('v0.6.1')]), 200);
        }),
      );
      expect((await checker.checkForUpdate())?.tagName, 'v0.6.1');
      expect(seen.map((uri) => uri.host), [
        'api.github.com',
        'edge.example.org',
      ]);
    },
  );

  test('release proxy credentials apply to CONNECT and never to a bypassed origin', () async {
    // HttpServer rejects CONNECT authority-form targets. Observe that request
    // directly and stop before any external connection or TLS handshake.
    final proxy = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(proxy.close);
    addTearDown(() => origin.close(force: true));
    final proxied = <bool>[];
    final direct = <bool>[];
    final auth = 'Basic ${base64Encode(utf8.encode('reader:fixture:only'))}';
    proxy.listen((socket) async {
      final headers = StringBuffer();
      await for (final bytes in socket) {
        headers.write(ascii.decode(bytes));
        final lines = headers.toString().split('\r\n');
        if (!headers.toString().contains('\r\n\r\n')) continue;
        proxied.add(lines.first.startsWith('CONNECT ') &&
            lines.contains('proxy-authorization: $auth') &&
            !lines.any((line) => line.toLowerCase().startsWith('authorization:')));
        socket.write('HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n');
        await socket.close();
        break;
      }
    });
    origin.listen((request) async {
      direct.add(request.headers.value(HttpHeaders.proxyAuthorizationHeader) == null &&
          request.headers.value(HttpHeaders.authorizationHeader) == null);
      request.response.write('[]');
      await request.response.close();
    });
    for (final bypass in [false, true]) {
      final checker = ReleaseUpdateChecker(
        baseUrl: bypass ? 'http://127.0.0.1:${origin.port}' : 'https://release.example.test',
        proxyResolver: WindowsProxyResolver(
          isWindowsOverride: false,
          environment: {
            'HTTPS_PROXY': 'http://reader:fixture%3Aonly@127.0.0.1:${proxy.port}',
            if (bypass) 'NO_PROXY': '127.0.0.1',
          },
        ),
      );
      addTearDown(checker.close);
      await checker.checkForUpdate();
    }
    expect(proxied, [true]);
    expect(direct, [true]);
  });

  test('release discovery follows Windows proxy, bypass and reader fallback', () async {
    final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final seen = <String>[];
    for (final server in [proxy, origin]) {
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        seen.add('${server == proxy ? 'proxy' : 'origin'} ${req.uri.queryParameters['per_page']}');
        req.response.write(jsonEncode([_release('v0.6.1')]));
        await req.response.close();
      });
    }
    var reads = 0;
    final resolver = WindowsProxyResolver(
      isWindowsOverride: true, environment: const {},
      registryReader: () async {
        reads++;
        if (reads == 4) throw const FileSystemException('reader unavailable');
        return WindowsRegistryProxySettings(
          proxyEnable: true, proxyServer: '127.0.0.1:${proxy.port}',
          proxyOverride: reads == 3 ? '127.*' : '',
        );
      },
    );
    ReleaseUpdateChecker checkerFor(String baseUrl) {
      final checker = ReleaseUpdateChecker(
        currentVersion: '0.6.0', baseUrl: baseUrl, proxyResolver: resolver,
      );
      addTearDown(checker.close);
      return checker;
    }

    final checker = checkerFor('http://release.example.test');
    final local = checkerFor('http://127.0.0.1:${origin.port}');
    expect(reads, 0);
    expect((await checker.checkForUpdate())?.tagName, 'v0.6.1');
    expect((await checker.checkChannel(UpdateChannel.stable))?.tagName, 'v0.6.1');
    await local.checkForUpdate();
    await local.checkForUpdate();
    expect(seen, ['proxy 10', 'proxy null', 'origin 10', 'origin 10']);
    expect(reads, 4);
  });

  test('closing during Windows proxy lookup prevents the request', () async {
    final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => origin.close(force: true));
    var received = 0;
    origin.listen((request) async {
      received++;
      request.response.write('[]');
      await request.response.close();
    });
    final pending = Completer<WindowsRegistryProxySettings?>();
    final checker = ReleaseUpdateChecker(
      baseUrl: 'http://127.0.0.1:${origin.port}',
      proxyResolver: WindowsProxyResolver(
        isWindowsOverride: true, environment: const {},
        registryReader: () => pending.future,
      ),
    );
    final result = checker.checkForUpdate();
    checker.close();
    pending.complete(null);
    expect(await result, isNull);
    expect(received, 0);
  });

  test('proxy resolution shares the release check time budget', () async {
    final pending = Completer<WindowsRegistryProxySettings?>();
    final checker = ReleaseUpdateChecker(
      baseUrl: 'http://127.0.0.1:0',
      timeout: const Duration(milliseconds: 100),
      proxyResolver: WindowsProxyResolver(
        isWindowsOverride: true, environment: const {},
        registryReader: () => pending.future,
      ),
    );
    addTearDown(checker.close);
    await expectLater(checker.checkChannel(UpdateChannel.stable),
        throwsA(isA<TimeoutException>()));
    expect(await checker.checkForUpdate(), isNull);
    pending.complete(null);
  });

  test('explicit stable channel ignores flagged releases and SemVer prereleases', () async {
    final checker = ReleaseUpdateChecker(
      currentVersion: '0.9.0-beta.1',
      client: MockClient((_) async => http.Response(jsonEncode([
        _release('v1.0.0-rc.1'),
        _release('v1.0.0', prerelease: true),
        _release('v2.0.0', draft: true),
        _release('v0.9.3'),
      ]), 200)),
    );
    expect((await checker.checkChannel(UpdateChannel.stable))?.tagName, 'v0.9.3');
  });

  test('a checksum from a different release tag is not trusted', () async {
    final checker = _checker([
      _release('v1.0.0', assets: [
        {'name': 'SHA256SUMS.txt', 'size': 80,
         'browser_download_url': 'https://github.com/Moonhan2025/Vela-player/releases/download/v0.7.0/SHA256SUMS.txt'},
      ]),
    ]);
    expect((await checker.checkForUpdate())!.checksums, isNull);
  });

  test('preview channel paginates and exposes only trusted release assets', () async {
    Map<String, Object?> asset(String name, {String? url}) => {
      'name': name, 'size': 123,
      'browser_download_url': url ??
          'https://github.com/Moonhan2025/Vela-player/releases/download/v1.0.0-rc.10/$name',
    };
    final pages = <String>[];
    final checker = ReleaseUpdateChecker(
      currentVersion: '0.9.0',
      client: MockClient((request) async {
        final page = request.url.queryParameters['page']!;
        pages.add(page);
        return http.Response(
          jsonEncode(page == '1'
              ? [_release('v1.0.0-beta.9'), _release('v1.0.0-rc.2')]
              : [
                  _release('v1.0.0-rc.10', assets: [
                    asset('Vela-Setup-rc.exe'),
                    asset('Vela-rc-portable.zip'),
                    asset('SHA256SUMS.txt'),
                    asset('foreign-portable.zip', url: 'https://example.test/foreign-portable.zip'),
                  ]),
                  _release('v1.0.0', draft: true),
                ]),
          200,
          headers: page == '1' ? {'link': '<https://unused.test>; rel="next"'} : {},
        );
      }),
    );
    final release = (await checker.checkChannel(UpdateChannel.prerelease))!;
    expect(pages, ['1', '2']);
    expect(release.tagName, 'v1.0.0-rc.10');
    expect(release.isPrerelease, isTrue);
    expect(release.installer?.name, 'Vela-Setup-rc.exe');
    expect(release.portable?.name, 'Vela-rc-portable.zip');
    expect(release.checksums?.url.pathSegments.last, 'SHA256SUMS.txt');
  });

  test(
    'reports the newest SemVer release newer than the current build',
    () async {
      final release = await _checker(<Object?>[
        _release('v0.5.1'),
        _release('v0.6.1'),
        _release('v0.7.0'),
      ]).checkForUpdate();

      expect(release, isNotNull);
      expect(release!.tagName, 'v0.7.0');
      expect(release.htmlUrl, _htmlUrl);
      expect(release.version.toString(), '0.7.0');
    },
  );

  test('ignores legacy m2-portable-* tags and non SemVer tags', () async {
    final release = await _checker(<Object?>[
      _release('m2-portable-r4'),
      _release('m2-portable-r2'),
      _release('nightly-build'),
      _release('v0.7.0'),
    ]).checkForUpdate();

    expect(release, isNotNull);
    expect(release!.tagName, 'v0.7.0');
  });

  test('returns null for legacy tags only', () async {
    final release = await _checker(<Object?>[
      _release('m2-portable-r4'),
      _release('release-notes'),
    ]).checkForUpdate();

    expect(release, isNull);
  });

  test('skips drafts even when they are newer', () async {
    final release = await _checker(<Object?>[
      _release('v0.9.0', draft: true),
      _release('v0.6.2'),
    ]).checkForUpdate();

    expect(release, isNotNull);
    expect(release!.tagName, 'v0.6.2');
  });

  test('returns null for the same version', () async {
    final release = await _checker(<Object?>[
      _release('v0.6.1'),
    ], currentVersion: '0.6.1').checkForUpdate();

    expect(release, isNull);
  });

  test('returns null for older versions', () async {
    final release = await _checker(<Object?>[
      _release('v0.5.1'),
      _release('v0.6.0-dev.0'),
    ]).checkForUpdate();

    expect(release, isNull);
  });

  test('a prerelease build may upgrade to a newer prerelease', () async {
    final release = await _checker(<Object?>[
      _release('v0.6.0-rc.1'),
      _release('v0.6.0'),
    ]).checkForUpdate();

    expect(release, isNotNull);
    expect(release!.tagName, 'v0.6.0');
    expect(release.version.isPrerelease, isFalse);
  });

  test('a stable build ignores prerelease tags', () async {
    final release = await _checker(<Object?>[
      _release('v0.6.2-rc.1'),
      _release('v0.6.1-beta.3'),
    ], currentVersion: '0.6.0').checkForUpdate();

    expect(release, isNull);
  });

  test(
    'a prerelease tag outranks the same stable version only when newer',
    () async {
      // 0.6.0-rc.1 < 0.6.0, so a build already on 0.6.0 sees no update.
      final release = await _checker(<Object?>[
        _release('v0.6.0-rc.1'),
      ], currentVersion: '0.6.0').checkForUpdate();
      expect(release, isNull);

      // A build on 0.6.0-dev.1 does see the rc.
      final fromDev = await _checker(<Object?>[_release('v0.6.0-rc.1')])
          .checkForUpdate();
      expect(fromDev?.tagName, 'v0.6.0-rc.1');
    },
  );

  test('network failures are silent', () async {
    final client = MockClient((http.Request request) async {
      throw http.ClientException('offline');
    });
    addTearDown(client.close);
    final checker = ReleaseUpdateChecker(client: client);

    expect(await checker.checkForUpdate(), isNull);
  });

  test('403 rate limiting is silent', () async {
    final release = await _checker(<String, Object?>{
      'message': 'API rate limit exceeded',
    }, statusCode: 403).checkForUpdate();

    expect(release, isNull);
  });

  test('malformed JSON is silent', () async {
    final release = await _checker('{"tag_name": ').checkForUpdate();
    expect(release, isNull);
  });

  test('non-list JSON payload is silent', () async {
    final release = await _checker(<String, Object?>{'message': 'Not Found'})
        .checkForUpdate();
    expect(release, isNull);
  });

  test('entries with untrusted html_url are ignored', () async {
    final release = await _checker(<Object?>[
      _release(
        'v0.7.0',
        url: 'http://github.com/Moonhan2025/Vela-player/releases/tag/v0.7.0',
      ),
      _release(
        'v0.7.0',
        url: 'https://evil.example/Moonhan2025/Vela-player/releases',
      ),
      _release(
        'v0.6.5',
        url: 'https://github.com/Moonhan2025/Vela-player/releases/tag/v0.6.5',
      ),
    ]).checkForUpdate();

    expect(release, isNotNull);
    expect(release!.tagName, 'v0.6.5');
  });

  test('trusted release URL validation rejects foreign hosts and schemes', () {
    expect(isTrustedReleaseUrl(_htmlUrl), isTrue);
    expect(
      isTrustedReleaseUrl(
        'https://github.com/Moonhan2025/Vela-player/releases',
      ),
      isTrue,
    );
    expect(
      isTrustedReleaseUrl(
        'http://github.com/Moonhan2025/Vela-player/releases/tag/v1',
      ),
      isFalse,
    );
    expect(
      isTrustedReleaseUrl('https://github.com/other/repo/releases/tag/v1'),
      isFalse,
    );
    expect(isTrustedReleaseUrl('https://github.com.evil.example/x'), isFalse);
    expect(isTrustedReleaseUrl('not a url'), isFalse);
  });

  test('launch guard rejects shell metacharacters', () {
    expect(isLaunchableReleaseUrl(_htmlUrl), isTrue);
    expect(
      isLaunchableReleaseUrl(
        'https://github.com/Moonhan2025/Vela-player/releases/tag/v1&calc',
      ),
      isFalse,
    );
    expect(
      isLaunchableReleaseUrl(
        'https://github.com/Moonhan2025/Vela-player/releases/tag/v1|calc',
      ),
      isFalse,
    );
  });

  test('semantic version ordering follows SemVer precedence', () {
    SemanticVersion parse(String raw) => SemanticVersion.tryParse(raw)!;

    expect(parse('0.6.0-dev.1').compareTo(parse('0.6.0-rc.1')), lessThan(0));
    expect(parse('0.6.0-rc.1').compareTo(parse('0.6.0')), lessThan(0));
    expect(parse('0.6.0').compareTo(parse('0.6.0-rc.1')), greaterThan(0));
    expect(parse('0.10.0').compareTo(parse('0.9.9')), greaterThan(0));
    expect(parse('v1.0.0+3').compareTo(parse('1.0.0+7')), 0);
    expect(SemanticVersion.tryParse('m2-portable-r4'), isNull);
  });
}
