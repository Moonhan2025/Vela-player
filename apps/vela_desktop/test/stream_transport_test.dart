import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_episode_match.dart';
import 'package:vela_desktop/src/media/stream_repository_index.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_import.dart';
import 'package:vela_desktop/src/quality/windows_proxy_resolver.dart';

const _loopbackPolicy = StreamAddressPolicy.isolatedLoopbackForTesting(
  allowInsecureHttp: true,
);

StreamTransport _loopback(
  Set<String> hosts, {
  Duration timeout = const Duration(seconds: 4),
  int maxResponseBytes = 1024 * 1024,
  int maxConcurrentRequests = 4,
  Duration minimumRequestInterval = Duration.zero,
  Future<List<InternetAddress>> Function(String host)? resolveHostForTesting,
}) => StreamTransport(
  allowedHosts: hosts,
  addressPolicy: _loopbackPolicy,
  timeout: timeout,
  maxResponseBytes: maxResponseBytes,
  maxConcurrentRequests: maxConcurrentRequests,
  minimumRequestInterval: minimumRequestInterval,
  resolveHostForTesting: resolveHostForTesting,
);

StreamTransport _production(
  Set<String> hosts, {
  Future<List<InternetAddress>> Function(String host)? resolveHostForTesting,
}) => StreamTransport(
  allowedHosts: hosts,
  timeout: const Duration(seconds: 2),
  resolveHostForTesting: resolveHostForTesting,
);

Future<HttpServer> _serve(FutureOr<void> Function(HttpRequest request) handler) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) async {
    try {
      await handler(request);
    } catch (_) {
      try {
        await request.response.close();
      } catch (_) {
        // Client cancelled the connection.
      }
    }
  });
  addTearDown(() => server.close(force: true));
  return server;
}

Future<({ServerSocket server, List<String> requests})> _rawProxyServer() async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final requests = <String>[];
  addTearDown(() async {
    await server.close();
  });
  server.listen((socket) {
    final buffer = <int>[];
    var responded = false;
    socket.listen(
      (data) {
        buffer.addAll(data);
        if (responded) return;
        final text = utf8.decode(buffer, allowMalformed: true);
        if (!text.contains('\r\n\r\n')) return;
        responded = true;
        requests.add(text);
        socket.write(
          'HTTP/1.1 502 Bad Gateway\r\n'
          'Content-Length: 0\r\n'
          'Connection: close\r\n'
          '\r\n',
        );
        unawaited(
          socket.flush().then((_) => socket.close()).catchError((_) {}),
        );
      },
      onError: (_) {},
      cancelOnError: false,
    );
  });
  return (server: server, requests: requests);
}

ResolvedProxy _resolvedProxy(
  Uri uri, {
  List<String> bypassHosts = const <String>[],
}) => ResolvedProxy(
  source: ProxyResolutionSource.environment,
  proxyUri: uri,
  bypassHosts: bypassHosts,
  displayLabel: 'test system proxy',
  diagnosticMode: DiagnosticProxyMode.system,
);

Uri _url(HttpServer server, String path) =>
    Uri.parse('http://127.0.0.1:${server.port}$path');

bool _containsBytes(List<int> haystack, List<int> needle) {  if (needle.isEmpty) return true;
  for (var i = 0; i + needle.length <= haystack.length; i++) {
    var matched = true;
    for (var j = 0; j < needle.length; j++) {
      if (haystack[i + j] != needle[j]) {
        matched = false;
        break;
      }
    }
    if (matched) return true;
  }
  return false;
}

void main() {
  test(
    'verified IPv6 fallback to IPv4 reuses one socket and revalidates DNS',
    () async {
      final ports = <int>[];
      final server = await _serve((r) async {
        ports.add(r.connectionInfo!.remotePort);
        expect(r.persistentConnection, isTrue);
        r.response.write('ok');
        await r.response.close();
      });
      var resolves = 0;
      final client = _loopback(
        {'media.test'},
        resolveHostForTesting: (_) async {
          resolves++;
          return [
            InternetAddress.loopbackIPv6,
            InternetAddress.loopbackIPv4,
            if (resolves == 3) InternetAddress('10.0.0.1'),
          ];
        },
      );
      addTearDown(client.close);
      final uri = Uri.parse('http://media.test:${server.port}/segment');
      expect((await client.get(uri)).status, StreamFetchStatus.ok);
      expect((await client.get(uri)).status, StreamFetchStatus.ok);
      expect((await client.get(uri)).status, StreamFetchStatus.blockedAddress);
      expect(ports, hasLength(2));
      expect(ports.toSet(), hasLength(1));
    },
  );

  HttpOverrides.global = null;

  group('address policy', () {
    test('production rejects private, loopback, reserved and mapped addresses', () {
      for (final raw in [
        '0.0.0.0',
        '10.0.0.1',
        '100.64.0.1',
        '127.0.0.1',
        '169.254.1.1',
        '172.16.0.1',
        '192.0.0.1',
        '192.0.2.1',
        '192.168.1.1',
        '198.18.0.1',
        '198.51.100.1',
        '203.0.113.1',
        '224.0.0.1',
        '240.0.0.1',
        '255.255.255.255',
        '::',
        '::1',
        'fc00::1',
        'fe80::1',
        'ff02::1',
        '2001:db8::1',
        '2001::1',
        '2002:7f00:1::1',
        '::ffff:127.0.0.1',
        '::ffff:10.0.0.1',
      ]) {
        expect(
          StreamAddressPolicy.isPublicAddress(InternetAddress(raw)),
          isFalse,
          reason: raw,
        );
      }
      for (final raw in ['1.1.1.1', '8.8.8.8', '93.184.216.34', '2606:4700:4700::1111']) {
        expect(
          StreamAddressPolicy.isPublicAddress(InternetAddress(raw)),
          isTrue,
          reason: raw,
        );
      }
    });

    test('isolated loopback policy permits loopback only', () {
      expect(_loopbackPolicy.allowsAddress(InternetAddress('127.0.0.1')), isTrue);
      expect(_loopbackPolicy.allowsAddress(InternetAddress('::1')), isTrue);
      expect(_loopbackPolicy.allowsAddress(InternetAddress('10.0.0.1')), isFalse);
      expect(_loopbackPolicy.allowsAddress(InternetAddress('8.8.8.8')), isFalse);
    });

    test('desktop policy allows only exact TUN fake-ip ranges and keeps SSRF guards', () {
      const production = StreamAddressPolicy.production();
      const desktop = StreamAddressPolicy.desktop();
      expect(production.allowTunFakeIp, isFalse);
      expect(production.useSystemProxy, isFalse);
      expect(desktop.allowTunFakeIp, isTrue);
      expect(desktop.useSystemProxy, isTrue);
      expect(desktop.isLoopbackTest, isFalse);
      expect(desktop.allowsInsecureHttp, isFalse);

      for (final raw in [
        '198.18.0.1',
        '198.18.0.134',
        '198.19.255.254',
        'fdfe:dcba:9876::6b',
        'fdfe:dcba:9876:1::1',
        'fc00::1',
        'fc3f:ffff:ffff:ffff:ffff:ffff:ffff:ffff',
      ]) {
        final address = InternetAddress(raw);
        expect(StreamAddressPolicy.isTunFakeIpAddress(address), isTrue, reason: raw);
        expect(desktop.allowsAddress(address), isTrue, reason: raw);
        expect(production.allowsAddress(address), isFalse, reason: raw);
        expect(StreamAddressPolicy.isPublicAddress(address), isFalse, reason: raw);
      }

      for (final raw in [
        '0.0.0.1',
        '10.0.0.1',
        '100.64.0.1',
        '127.0.0.1',
        '169.254.1.1',
        '172.16.0.1',
        '192.168.1.1',
        '224.0.0.1',
        '::',
        '::1',
        'fe80::1',
        'ff02::1',
        'fd12:3456:789a::1',
        'fc40::1',
      ]) {
        final address = InternetAddress(raw);
        expect(StreamAddressPolicy.isTunFakeIpAddress(address), isFalse, reason: raw);
        expect(desktop.allowsAddress(address), isFalse, reason: raw);
      }

      expect(
        () => StreamTransport(
          allowedHosts: const {'198.18.0.134'},
          addressPolicy: const StreamAddressPolicy.desktop(),
        ),
        throwsArgumentError,
      );
      expect(
        () => StreamTransport(
          allowedHosts: const {'fdfe:dcba:9876::6b'},
          addressPolicy: const StreamAddressPolicy.desktop(),
        ),
        throwsArgumentError,
      );
    });
  });

  group('desktop fake-ip and system proxy', () {
    test('desktop transport accepts fake-ip DNS while production rejects it', () async {
      final addresses = <InternetAddress>[
        InternetAddress('198.18.0.134'),
        InternetAddress('fdfe:dcba:9876::6b'),
      ];
      final desktop = StreamTransport(
        allowedHosts: const {'fakeip.example'},
        addressPolicy: const StreamAddressPolicy.desktop(useSystemProxy: false),
        timeout: const Duration(milliseconds: 250),
        resolveHostForTesting: (_) async => addresses,
      );
      addTearDown(desktop.close);
      final desktopResult = await desktop.get(
        Uri.parse('https://fakeip.example/index.json'),
      );
      expect(
        desktopResult.status,
        isNot(StreamFetchStatus.blockedAddress),
        reason: 'exact TUN fake-ip ranges must pass _resolveVerified',
      );

      final mixed = StreamTransport(
        allowedHosts: const {'fakeip.example'},
        addressPolicy: const StreamAddressPolicy.desktop(useSystemProxy: false),
        timeout: const Duration(seconds: 2),
        resolveHostForTesting: (_) async => <InternetAddress>[
          InternetAddress('198.18.0.134'),
          InternetAddress('10.0.0.1'),
        ],
      );
      addTearDown(mixed.close);
      expect(
        (await mixed.get(Uri.parse('https://fakeip.example/index.json'))).status,
        StreamFetchStatus.blockedAddress,
      );

      final production = StreamTransport(
        allowedHosts: const {'fakeip.example'},
        timeout: const Duration(seconds: 2),
        resolveHostForTesting: (_) async => addresses,
      );
      addTearDown(production.close);
      expect(
        (await production.get(Uri.parse('https://fakeip.example/index.json')))
            .status,
        StreamFetchStatus.blockedAddress,
      );
    });

    test('desktop transport retains private-address blocks without system proxy', () async {
      final transport = StreamTransport(
        allowedHosts: const {'private.example'},
        addressPolicy: const StreamAddressPolicy.desktop(useSystemProxy: false),
        timeout: const Duration(seconds: 2),
        resolveHostForTesting: (_) async => <InternetAddress>[
          InternetAddress('10.0.0.1'),
        ],
      );
      addTearDown(transport.close);
      final result = await transport.get(
        Uri.parse('https://private.example/index.json'),
      );
      expect(result.status, StreamFetchStatus.blockedAddress);
    });

    test('desktop transport routes through injected proxy with pinned target DNS', () async {
      final proxy = await _rawProxyServer();
      final proxyUri = Uri.parse('http://127.0.0.1:${proxy.server.port}');
      var dnsCalls = 0;
      final transport = StreamTransport(
        allowedHosts: const {'example.com'},
        addressPolicy: const StreamAddressPolicy.desktop(),
        timeout: const Duration(seconds: 3),
        resolveProxyForTesting: () async => _resolvedProxy(proxyUri),
        resolveHostForTesting: (_) async {
          dnsCalls++;
          return [InternetAddress('8.8.8.8')];
        },
      );
      addTearDown(transport.close);
      final result = await transport.get(
        Uri.parse('https://example.com/index.json'),
      );
      expect(result.status, isNot(StreamFetchStatus.blockedAddress));
      expect(dnsCalls, 1);
      expect(proxy.requests, isNotEmpty);
      expect(
        proxy.requests.first,
        startsWith('CONNECT 8.8.8.8:443 HTTP/1.1'),
      );

      final range = await transport.openRange(
        Uri.parse('https://example.com/video.mp4'),
        start: 0,
        end: 15,
      );
      expect(range.status, isNot(StreamFetchStatus.blockedAddress));
      expect(dnsCalls, 2);
      expect(proxy.requests.length, greaterThanOrEqualTo(2));
    });

    test('desktop transport honors proxy bypass before direct verification', () async {
      final proxy = await _rawProxyServer();
      final proxyUri = Uri.parse('http://127.0.0.1:${proxy.server.port}');
      final transport = StreamTransport(
        allowedHosts: const {'bypass.example'},
        addressPolicy: const StreamAddressPolicy.desktop(),
        timeout: const Duration(seconds: 2),
        resolveProxyForTesting: () async => _resolvedProxy(
          proxyUri,
          bypassHosts: const <String>['bypass.example'],
        ),
        resolveHostForTesting: (_) async => <InternetAddress>[
          InternetAddress('10.0.0.1'),
        ],
      );
      addTearDown(transport.close);
      final result = await transport.get(
        Uri.parse('https://bypass.example/index.json'),
      );
      expect(result.status, StreamFetchStatus.blockedAddress);
      expect(proxy.requests, isEmpty);
    });

    test('desktop transport caches proxy resolution and respects disabled useSystemProxy', () async {
      var resolveCalls = 0;
      final cached = StreamTransport(
        allowedHosts: const {'cached.example'},
        addressPolicy: const StreamAddressPolicy.desktop(),
        timeout: const Duration(seconds: 2),
        resolveProxyForTesting: () async {
          resolveCalls++;
          return ResolvedProxy.direct;
        },
        resolveHostForTesting: (_) async => <InternetAddress>[
          InternetAddress('10.0.0.1'),
        ],
      );
      addTearDown(cached.close);
      await cached.get(Uri.parse('https://cached.example/a'));
      await cached.get(Uri.parse('https://cached.example/b'));
      expect(resolveCalls, 1);

      var disabledCalls = 0;
      final disabled = StreamTransport(
        allowedHosts: const {'disabled.example'},
        addressPolicy: const StreamAddressPolicy.desktop(
          useSystemProxy: false,
        ),
        timeout: const Duration(seconds: 2),
        resolveProxyForTesting: () async {
          disabledCalls++;
          return ResolvedProxy.direct;
        },
        resolveHostForTesting: (_) async => <InternetAddress>[
          InternetAddress('10.0.0.1'),
        ],
      );
      addTearDown(disabled.close);
      expect(
        (await disabled.get(Uri.parse('https://disabled.example/a'))).status,
        StreamFetchStatus.blockedAddress,
      );
      expect(disabledCalls, 0);
    });

    test('invalid resolved proxy URI falls back to direct verification', () async {
      final transport = StreamTransport(
        allowedHosts: const {'invalid-proxy.example'},
        addressPolicy: const StreamAddressPolicy.desktop(),
        timeout: const Duration(seconds: 2),
        resolveProxyForTesting: () async => _resolvedProxy(
          Uri.parse('socks5://127.0.0.1:1080'),
        ),
        resolveHostForTesting: (_) async => <InternetAddress>[
          InternetAddress('10.0.0.1'),
        ],
      );
      addTearDown(transport.close);
      expect(
        (await transport.get(
          Uri.parse('https://invalid-proxy.example/a'),
        )).status,
        StreamFetchStatus.blockedAddress,
      );
    });
  });

  group('desktop policy wiring', () {
    test('StreamPlayRequest defaults to desktop policy and forwards it to internal transport', () async {
      final defaultRequest = StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: const <CompiledStreamRule>[],
        work: StreamEpisodeQuery(
          aliases: const <String>['Target Work'],
          seasonNumber: 2,
          kind: StreamEpisodeKind.episode,
          episodeNumber: 1,
        ),
        episode: LogicalEpisodeKey('series-target', 's02e01'),
        open: (_) async => false,
      );
      expect(defaultRequest.addressPolicy.allowTunFakeIp, isTrue);
      expect(defaultRequest.addressPolicy.useSystemProxy, isTrue);

      final proxy = await _rawProxyServer();
      final baseUrl = 'https://unresolvable.invalid';
      final payload = <String, Object?>{
        'name': 'Proxy Policy Rule',
        'version': '1',
        'enabled': true,
        'baseUrl': baseUrl,
        'searchMode': 'xpath',
        'searchURL': '/search?q=@keyword',
        'searchList': "//li[@class='hit']",
        'searchName': ".//span[@class='name']/text()",
        'searchResult': ".//a/@href",
        'chapterMode': 'xpath',
        'chapterRoads': "//div[@class='road']",
        'chapterResult': './a',
        'userAgent': 'VelaFixture/1.0',
      };
      final entry = const StreamRuleImporter().importPayload(payload).entries.single;
      expect(entry.disposition, StreamRuleImportDisposition.added);
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[entry.compiled!],
          work: StreamEpisodeQuery(
            aliases: const <String>['Target Work'],
            seasonNumber: 2,
            kind: StreamEpisodeKind.episode,
            episodeNumber: 1,
          ),
          episode: LogicalEpisodeKey('series-target', 's02e01'),
          addressPolicy: const StreamAddressPolicy.desktop(),
          resolveProxyForTesting: () async => _resolvedProxy(
            Uri.parse('http://127.0.0.1:${proxy.server.port}'),
          ),
          open: (_) async => false,
        ),
      );
      expect(result.opened, isFalse);
      // An unresolvable rule origin cannot be delegated to the proxy.
      expect(proxy.requests, isEmpty);
    });
  });

  group('public HTTPS media CDN transport', () {
    test('allows public HTTPS cross-site targets and strips unsafe headers', () async {
      final proxy = await _rawProxyServer();
      final transport = StreamTransport(
        allowedHosts: const <String>{'alpha.example.test'},
        addressPolicy: const StreamAddressPolicy.desktop(),
        hostPolicy: StreamTransportHostPolicy.publicHttpsMediaOnly,
        timeout: const Duration(seconds: 3),
        resolveProxyForTesting: () async => _resolvedProxy(
          Uri.parse('http://127.0.0.1:${proxy.server.port}'),
        ),
        resolveHostForTesting: (_) async {
          return [InternetAddress('8.8.4.4')];
        },
      );
      addTearDown(transport.close);
      final result = await transport.get(
        Uri.parse('https://cdn.other.example.test/video/index.m3u8'),
        headers: const <String, String>{
          'Referer': 'https://alpha.example.test/play/1',
          'User-Agent': 'VelaFixture/1.0',
          'Origin': 'https://alpha.example.test',
          'Cookie': 'session=secret',
          'Authorization': 'Bearer secret',
        },
      );
      expect(result.status, isNot(StreamFetchStatus.hostNotAllowed));
      expect(result.status, isNot(StreamFetchStatus.blockedHeader));
      expect(proxy.requests, isNotEmpty);
      final request = proxy.requests.first;
      expect(request, startsWith('CONNECT 8.8.4.4:443 HTTP/1.1'));
      expect((await transport.get(Uri.parse('http://cdn.other.example.test/video.mp4'))).status,
          StreamFetchStatus.schemeNotAllowed);
      for (final uri in const <String>[
        'https://cdn.other.example.test:8443/video.mp4',
      ]) {
        final allowed = await transport.get(Uri.parse(uri));
        expect(allowed.status, isNot(StreamFetchStatus.schemeNotAllowed));
        expect(allowed.status, isNot(StreamFetchStatus.portNotAllowed));
      }

      final seenHeaders = <String, String>{};
      final mediaServer = await _serve((request) async {
        request.headers.forEach((name, values) {
          seenHeaders[name.toLowerCase()] = values.join(', ');
        });
        request.response.write('media');
        await request.response.close();
      });
      final loopbackMedia = StreamTransport(
        allowedHosts: const <String>{},
        addressPolicy: const StreamAddressPolicy.isolatedLoopbackForTesting(
          allowInsecureHttp: true,
        ),
        hostPolicy: StreamTransportHostPolicy.publicHttpsMediaOnly,
        timeout: const Duration(seconds: 3),
        minimumRequestInterval: Duration.zero,
      );
      addTearDown(loopbackMedia.close);
      final loopbackResult = await loopbackMedia.get(
        _url(mediaServer, '/video.m3u8'),
        headers: const <String, String>{
          'Referer': 'https://alpha.example.test/play/1',
          'User-Agent': 'VelaFixture/1.0',
          'Origin': 'https://alpha.example.test',
          'Cookie': 'session=secret',
          'Authorization': 'Bearer secret',
        },
      );
      expect(loopbackResult.status, StreamFetchStatus.ok);
      expect(
        seenHeaders['referer'],
        'https://alpha.example.test/play/1',
      );
      expect(seenHeaders['user-agent'], 'VelaFixture/1.0');
      expect(seenHeaders['origin'], 'https://alpha.example.test');
      expect(seenHeaders['cookie'], 'session=secret');
      expect(seenHeaders.containsKey('authorization'), isFalse);

      for (final (uri, status) in <(Uri, StreamFetchStatus)>[
        (
          Uri.parse('https://127.0.0.1/video.mp4'),
          StreamFetchStatus.blockedAddress,
        ),
        (
          Uri.parse('https://10.0.0.1/video.mp4'),
          StreamFetchStatus.blockedAddress,
        ),
      ]) {
        final rejected = await transport.get(uri);
        expect(rejected.status, status, reason: uri.toString());
      }
    });

    test('proxy checks every DNS answer for public HLS and Range', () async {
      final proxy = await _rawProxyServer();
      var ips = <InternetAddress>[];
      final transport = StreamTransport(
        allowedHosts: const {},
        addressPolicy: const StreamAddressPolicy.desktop(),
        hostPolicy: StreamTransportHostPolicy.publicHttpsMediaOnly,
        minimumRequestInterval: Duration.zero,
        resolveProxyForTesting: () async => _resolvedProxy(
          Uri.parse('http://127.0.0.1:${proxy.server.port}'),
        ),
        resolveHostForTesting: (_) async => ips,
      );
      addTearDown(transport.close);
      final url = Uri.parse('https://cdn.example.test/segment.ts');
      for (final ip in [null,'127.0.0.1','::1','192.168.1.1','169.254.169.254','fc00::1','198.18.0.1']) {
        ips = ip == null ? [] : [InternetAddress('8.8.8.8'),InternetAddress(ip)];
        expect((await transport.get(url)).status,StreamFetchStatus.blockedAddress);
        expect((await transport.openRange(url,start:0,end:15)).status,StreamFetchStatus.blockedAddress);
      }
      expect(proxy.requests,isEmpty);
      ips = [InternetAddress('198.18.0.8'), InternetAddress('fdfe:dcba:9876::1')];
      await transport.get(url);
      expect(proxy.requests.single,startsWith('CONNECT cdn.example.test:443 '));
    });

    test('public HTTPS media policy rejects downgrade redirects', () {
      final current = Uri.parse('https://cdn.example.test/video/master.m3u8');
      expect(() => StreamTransport.resolveRedirectForPolicy(
        current,
        'http://edge.example.test:8080/video/seg.ts',
        hostPolicy: StreamTransportHostPolicy.publicHttpsMediaOnly,
      ), throwsA(isA<Exception>()));
      expect(
        () => StreamTransport.resolveRedirectForPolicy(
          current,
          'http://edge.example.test/video/seg.ts',
          hostPolicy: StreamTransportHostPolicy.explicitAllowlist,
        ),
        throwsA(isA<Exception>()),
      );
      expect(
        () => StreamTransport.resolveRedirectForPolicy(
          current,
          'ftp://edge.example.test/video/seg.ts',
          hostPolicy: StreamTransportHostPolicy.publicHttpsMediaOnly,
        ),
        throwsA(isA<Exception>()),
      );
    });

    test('HLS parser allows cross-site public HTTPS segments only when enabled', () {
      const body = '#EXTM3U\n'
          '#EXT-X-TARGETDURATION:4\n'
          '#EXT-X-PLAYLIST-TYPE:VOD\n'
          '#EXTINF:4,\n'
          'https://cdn2.other.example.test/seg0.ts\n'
          '#EXT-X-ENDLIST\n';
      final playlist = HlsPlaylistParser.parse(
        body,
        baseUri: Uri.parse('https://cdn.other.example.test/index.m3u8'),
        allowPublicHttps: true,
      );
      expect(playlist.segments.single.uri.host, 'cdn2.other.example.test');
      final httpNonDefault = HlsPlaylistParser.parse(
        '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\n'
        'http://cdn2.other.example.test:8443/seg0.ts\n#EXT-X-ENDLIST\n',
        baseUri: Uri.parse('http://cdn.other.example.test/index.m3u8'),
        allowPublicHttps: true,
      );
      expect(
        httpNonDefault.segments.single.uri.toString(),
        'http://cdn2.other.example.test:8443/seg0.ts',
      );
      expect(
        () => HlsPlaylistParser.parse(
          '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\n'
          'https://10.0.0.1/seg0.ts\n#EXT-X-ENDLIST\n',
          baseUri: Uri.parse('https://cdn.other.example.test/index.m3u8'),
          allowPublicHttps: true,
        ),
        throwsA(isA<HlsPlaylistException>()),
      );
      expect(
        () => HlsPlaylistParser.parse(
          body,
          baseUri: Uri.parse('https://alpha.example.test/index.m3u8'),
          allowedHosts: const <String>{'alpha.example.test'},
        ),
        throwsA(isA<HlsPlaylistException>()),
      );
    });
  });

  group('transport validation and cancellation safety', () {
    test('production allows public http and non-443 schemes until address checks', () async {
      final transport = _production(
        {'example.com'},
        resolveHostForTesting: (_) async => const <InternetAddress>[],
      );
      expect(
        (await transport.get(Uri.parse('http://example.com:8443/a.m3u8'))).status,
        StreamFetchStatus.blockedAddress,
      );
      expect(
        (await transport.get(Uri.parse('ftp://example.com/a.m3u8'))).status,
        StreamFetchStatus.schemeNotAllowed,
      );
    });

    test('production rejects unlisted host and malformed URI', () async {
      final transport = _production({'example.com'});
      expect(
        (await transport.get(Uri.parse('https://other.example/a'))).status,
        StreamFetchStatus.hostNotAllowed,
      );
      expect(
        (await transport.get(Uri.parse('https://example.com/a#frag'))).status,
        StreamFetchStatus.invalidRequest,
      );
      expect(
        (await transport.get(
          Uri.parse('https://example.com/a?token=secret-value'),
        )).status,
        StreamFetchStatus.invalidRequest,
      );
      expect(
        (await transport.get(
          Uri.parse('https://example.com/a'),
          headers: const {'X-Test': 'ok\r\nInjected: 1'},
        )).status,
        StreamFetchStatus.blockedHeader,
      );
    });

    test('production rejects loopback or mixed DNS answers', () async {
      final loopback = _production(
        {'localhost'},
        resolveHostForTesting: (_) async => [InternetAddress('127.0.0.1')],
      );
      expect(
        (await loopback.get(Uri.parse('https://localhost/a'))).status,
        StreamFetchStatus.blockedAddress,
      );
      final mixed = _production(
        {'mixed.example'},
        resolveHostForTesting: (_) async => [
          InternetAddress('8.8.8.8'),
          InternetAddress('10.0.0.1'),
        ],
      );
      expect(
        (await mixed.get(Uri.parse('https://mixed.example/a'))).status,
        StreamFetchStatus.blockedAddress,
      );
      final empty = _production(
        {'empty.example'},
        resolveHostForTesting: (_) async => const <InternetAddress>[],
      );
      expect(
        (await empty.get(Uri.parse('https://empty.example/a'))).status,
        StreamFetchStatus.blockedAddress,
      );
      final mixedV6 = _production(
        {'mixed6.example'},
        resolveHostForTesting: (_) async => [
          InternetAddress('2606:4700:4700::1111'),
          InternetAddress('::1'),
        ],
      );
      expect(
        (await mixedV6.get(Uri.parse('https://mixed6.example/a'))).status,
        StreamFetchStatus.blockedAddress,
      );
    });

    test('production allows non-443 ports and rejects rule-supplied Range headers', () async {
      final transport = _production(
        {'example.com'},
        resolveHostForTesting: (_) async => const <InternetAddress>[],
      );
      expect(
        (await transport.get(Uri.parse('https://example.com:8443/a'))).status,
        StreamFetchStatus.blockedAddress,
      );
      expect(
        (await transport.get(
          Uri.parse('https://example.com/a'),
          headers: const {'Range': 'bytes=0-1'},
        )).status,
        StreamFetchStatus.blockedHeader,
      );
      expect(
        (await transport.get(
          Uri.parse('https://example.com/a'),
          headers: const {'If-Range': '"etag"'},
        )).status,
        StreamFetchStatus.blockedHeader,
      );
      expect(
        (await transport.get(
          Uri.parse('https://example.com/a'),
          headers: const {'Content-Range': 'bytes 0-1/2'},
        )).status,
        StreamFetchStatus.blockedHeader,
      );
    });

    test('production rejects IP literal allowlist entries and empty domains', () {
      expect(
        () => _production({'127.0.0.1'}),
        throwsArgumentError,
      );
      expect(() => _production({'localhost'}), returnsNormally);
      expect(() => StreamTransport(allowedHosts: const {}), returnsNormally);
    });

    test('post template rejects unresolved or malformed placeholders', () async {
      final transport = _production({'example.com'});
      for (final template in ['a={{missing}}', 'a={{name', 'a=name}}', 'a={{bad-name}}']) {
        final result = await transport.postTemplate(
          uri: Uri.parse('https://example.com/submit'),
          bodyTemplate: template,
          variables: const {'name': 'x'},
        );
        expect(result.status, StreamFetchStatus.blockedPostTemplate, reason: template);
      }
      final badType = await transport.postTemplate(
        uri: Uri.parse('https://example.com/submit'),
        bodyTemplate: 'a={{name}}',
        variables: const {'name': 'x'},
        contentType: 'text/html',
      );
      expect(badType.status, StreamFetchStatus.blockedPostTemplate);
    });

    test('closed transport fails closed', () async {
      final transport = _production({'example.com'});
      transport.close();
      expect(
        (await transport.get(Uri.parse('https://example.com/a'))).status,
        StreamFetchStatus.closed,
      );
    });
  });

  group('loopback transport', () {
    test('GET succeeds with headers and returns bounded response', () async {
      Map<String, String?> seen = {};
      final server = await _serve((request) async {
        seen = {
          'auth': request.headers.value('authorization'),
          'custom': request.headers.value('x-custom'),
        };
        request.response.write('ok-body');
        await request.response.close();
      });
      final transport = _loopback({'127.0.0.1'});
      final result = await transport.get(
        _url(server, '/v'),
        headers: const {
          'Authorization': 'Bearer secret-token-value',
          'X-Custom': 'yes',
        },
      );
      expect(result.status, StreamFetchStatus.ok);
      expect(result.response!.statusCode, 200);
      expect(utf8.decode(result.response!.bodyBytes), 'ok-body');
      expect(seen['auth'], 'Bearer secret-token-value');
      expect(seen['custom'], 'yes');
    });

    test('single range GET validates 206 content-range and returns metadata', () async {
      String? rangeHeader;
      String? acceptEncoding;
      final payload = utf8.encode('0123456789');
      final server = await _serve((request) async {
        rangeHeader = request.headers.value('range');
        acceptEncoding = request.headers.value('accept-encoding');
        final match = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(rangeHeader ?? '');
        if (match == null) {
          request.response.statusCode = 400;
          await request.response.close();
          return;
        }
        final start = int.parse(match.group(1)!);
        final end = int.parse(match.group(2)!);
        request.response.statusCode = 206;
        request.response.headers.set(
          'content-range',
          'bytes $start-$end/${payload.length}',
        );
        request.response.headers.contentLength = end - start + 1;
        request.response.add(payload.sublist(start, end + 1));
        await request.response.close();
      });
      final transport = _loopback({'127.0.0.1'});
      final result = await transport.getRange(
        _url(server, '/media.bin'),
        start: 2,
        end: 5,
      );
      expect(result.status, StreamFetchStatus.ok);
      expect(result.response!.statusCode, 206);
      expect(utf8.decode(result.response!.bodyBytes), '2345');
      expect(result.response!.rangeStart, 2);
      expect(result.response!.rangeEnd, 5);
      expect(result.response!.totalBytes, 10);
      expect(rangeHeader, 'bytes=2-5');
      expect(acceptEncoding, 'identity');
    });

    test('range API rejects invalid bounds, oversize and timeout overrides before network', () async {
      var hits = 0;
      final server = await _serve((request) async {
        hits++;
        request.response.statusCode = 500;
        await request.response.close();
      });
      final transport = _loopback({'127.0.0.1'}, maxResponseBytes: 8);
      final uri = _url(server, '/media.bin');
      expect(
        (await transport.getRange(uri, start: -1, end: 1)).status,
        StreamFetchStatus.invalidRequest,
      );
      expect(
        (await transport.getRange(uri, start: 2, end: 1)).status,
        StreamFetchStatus.invalidRequest,
      );
      expect(
        (await transport.getRange(uri, start: 0, end: 8)).status,
        StreamFetchStatus.invalidRequest,
      );
      expect(
        (await transport.getRange(uri, start: 0, end: 4, maxBytes: 4)).status,
        StreamFetchStatus.invalidRequest,
      );
      expect(
        (await transport.getRange(uri, start: 0, end: 1, maxBytes: 9)).status,
        StreamFetchStatus.invalidRequest,
      );
      expect(
        (await transport.getRange(
          uri,
          start: 0,
          end: 1,
          timeout: const Duration(seconds: 5),
        )).status,
        StreamFetchStatus.invalidRequest,
      );
      expect(
        (await transport.getRange(
          uri,
          start: 0,
          end: 1,
          timeout: Duration.zero,
        )).status,
        StreamFetchStatus.invalidRequest,
      );
      expect(hits, 0);
    });

    test('range response validation rejects ignored range, mismatch, length, encoding and 416', () async {
      final payload = utf8.encode('0123456789');
      final gzipBody = gzip.encode(payload.sublist(0, 2));
      final server = await _serve((request) async {
        final path = request.uri.path;
        if (path == '/full') {
          request.response.statusCode = 200;
          request.response.add(payload);
          request.response.headers.contentLength = payload.length;
        } else if (path == '/mismatch') {
          request.response.statusCode = 206;
          request.response.headers.set('content-range', 'bytes 0-2/10');
          request.response.headers.contentLength = 2;
          request.response.add(payload.sublist(0, 2));
        } else if (path == '/short') {
          request.response.statusCode = 206;
          request.response.headers.set('content-range', 'bytes 0-1/10');
          request.response.headers.contentLength = 1;
          request.response.add(payload.sublist(0, 1));
        } else if (path == '/gzip') {
          request.response.statusCode = 206;
          request.response.headers.set('content-range', 'bytes 0-1/10');
          request.response.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
          request.response.headers.contentLength = gzipBody.length;
          request.response.add(gzipBody);
        } else if (path == '/416') {
          request.response.statusCode = 416;
        }
        await request.response.close();
      });
      final transport = _loopback({'127.0.0.1'});
      for (final path in ['/full', '/mismatch', '/short', '/gzip']) {
        final result = await transport.getRange(_url(server, path), start: 0, end: 1);
        expect(result.status, StreamFetchStatus.protocolError, reason: path);
      }
      final unsatisfied = await transport.getRange(_url(server, '/416'), start: 0, end: 1);
      expect(unsatisfied.status, StreamFetchStatus.httpError);
      expect(unsatisfied.statusCode, 416);
    });

    test('openRange streams single-range body and rejects caller Accept-Encoding', () async {
      String? rangeHeader;
      String? acceptEncoding;
      var hits = 0;
      final server = await _serve((request) async {
        hits++;
        rangeHeader = request.headers.value('range');
        acceptEncoding = request.headers.value('accept-encoding');
        request.response.statusCode = 206;
        request.response.headers.set('content-range', 'bytes 0-3/8');
        request.response.headers.contentLength = 4;
        request.response.write('ab');
        await request.response.flush();
        request.response.write('cd');
        await request.response.close();
      });
      final transport = _loopback({'127.0.0.1'});
      final rejected = await transport.openRange(
        _url(server, '/media.bin'),
        start: 0,
        end: 3,
        headers: const {'Accept-Encoding': 'gzip'},
      );
      expect(rejected.status, StreamFetchStatus.blockedHeader);
      expect(hits, 0);
      final result = await transport.openRange(
        _url(server, '/media.bin'),
        start: 0,
        end: 3,
      );
      expect(result.status, StreamFetchStatus.ok);
      expect(result.response!.statusCode, 206);
      expect(result.response!.rangeStart, 0);
      expect(result.response!.rangeEnd, 3);
      expect(result.response!.totalBytes, 8);
      expect(utf8.decode(await result.response!.body.expand((c) => c).toList()), 'abcd');
      expect(rangeHeader, 'bytes=0-3');
      expect(acceptEncoding, 'identity');
    });

    test('openRange rejects body larger than the requested interval', () async {
      final server = await _serve((request) async {
        request.response.statusCode = 206;
        request.response.headers.set('content-range', 'bytes 0-1/8');
        request.response.add(utf8.encode('abc'));
        await request.response.close();
      });
      final transport = _loopback({'127.0.0.1'});
      final result = await transport.openRange(
        _url(server, '/media.bin'),
        start: 0,
        end: 1,
      );
      expect(result.status, StreamFetchStatus.ok);
      await expectLater(result.response!.body.toList(), throwsA(anything));
    });

    test('range timeout override aborts a stalled response', () async {
      final release = Completer<void>();
      final server = await _serve((request) async {
        await release.future;
        request.response.statusCode = 206;
        request.response.headers.set('content-range', 'bytes 0-1/2');
        request.response.add(utf8.encode('01'));
        await request.response.close();
      });
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      final transport = _loopback({'127.0.0.1'});
      final result = await transport.getRange(
        _url(server, '/slow'),
        start: 0,
        end: 1,
        timeout: const Duration(milliseconds: 80),
      );
      expect(result.status, StreamFetchStatus.timeout);
    });

    test('https loopback performs TLS handshake and cancellation aborts unfinished handshake', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final accepted = <Socket>[];
      addTearDown(() async {
        for (final socket in accepted) {
          socket.destroy();
        }
        await server.close();
      });
      final hostBytes = utf8.encode('localhost');
      final clientHello = Completer<List<int>>();
      final socketClosed = Completer<void>();
      server.listen((socket) {
        accepted.add(socket);
        final buffer = <int>[];
        socket.listen(
          (chunk) {
            buffer.addAll(chunk);
            if (!clientHello.isCompleted &&
                buffer.length >= 5 &&
                _containsBytes(buffer, hostBytes)) {
              clientHello.complete(List<int>.from(buffer));
            }
          },
          onDone: () {
            if (!socketClosed.isCompleted) socketClosed.complete();
          },
          onError: (_) {
            if (!socketClosed.isCompleted) socketClosed.complete();
          },
          cancelOnError: true,
        );
      });
      final transport = StreamTransport(
        allowedHosts: const {'localhost'},
        addressPolicy: const StreamAddressPolicy.isolatedLoopbackForTesting(),
        timeout: const Duration(seconds: 5),
        minimumRequestInterval: Duration.zero,
        resolveHostForTesting: (_) async => <InternetAddress>[
          InternetAddress('127.0.0.1'),
        ],
      );
      final token = StreamRequestCancellation();
      final future = transport.get(
        Uri.parse('https://localhost:${server.port}/segment'),
        cancellation: token,
      );
      final hello = await clientHello.future.timeout(const Duration(seconds: 3));
      expect(hello.first, 0x16);
      expect(_containsBytes(hello, hostBytes), isTrue);
      token.cancel();
      final result = await future.timeout(
        const Duration(seconds: 2),
        onTimeout: () => throw TimeoutException('transport future'),
      );
      expect(result.status, StreamFetchStatus.cancelled);
      await socketClosed.future.timeout(
        const Duration(seconds: 2),
        onTimeout: () => throw TimeoutException('server socket close'),
      );
    });

    test('https loopback rejects plaintext instead of a TLS handshake', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close());
      server.listen((socket) {
        socket.listen(
          (_) {
            socket.write('HTTP/1.1 200 OK\r\n\r\n');
            socket.flush().whenComplete(socket.destroy);
          },
          onError: (_) => socket.destroy(),
        );
      });
      final transport = StreamTransport(
        allowedHosts: const {'localhost'},
        addressPolicy: const StreamAddressPolicy.isolatedLoopbackForTesting(),
        timeout: const Duration(seconds: 5),
        minimumRequestInterval: Duration.zero,
        resolveHostForTesting: (_) async => <InternetAddress>[
          InternetAddress('127.0.0.1'),
        ],
      );
      final result = await transport.get(
        Uri.parse('https://localhost:${server.port}/segment'),
      );
      expect(result.status, StreamFetchStatus.tlsError);
    });

    test('two redirects allowed, third rejected, loop rejected', () async {
      final server = await _serve((request) async {
        final path = request.uri.path;
        final next = switch (path) {
          '/r0' => '/r1',
          '/r1' => '/final',
          '/too0' => '/too1',
          '/too1' => '/too2',
          '/too2' => '/too3',
          '/loop' => '/loop',
          _ => null,
        };
        if (path == '/final') {
          request.response.write('done');
        } else if (path == '/too3') {
          request.response.write('too-far');
        } else if (next != null) {
          request.response.statusCode = 302;
          request.response.headers.set('location', next);
        }
        await request.response.close();
      });
      final transport = _loopback({'127.0.0.1'});
      final ok = await transport.get(_url(server, '/r0'));
      expect(ok.status, StreamFetchStatus.ok);
      expect(ok.redirects, 2);
      expect(utf8.decode(ok.response!.bodyBytes), 'done');
      final tooMany = await transport.get(_url(server, '/too0'));
      expect(tooMany.status, StreamFetchStatus.tooManyRedirects);
      final loop = await transport.get(_url(server, '/loop'));
      expect(loop.status, StreamFetchStatus.redirectLoop);
    });

    test('cross-origin redirect does not forward headers', () async {
      Map<String, String?>? targetHeaders;
      final target = await _serve((request) async {
        targetHeaders = {
          'auth': request.headers.value('authorization'),
          'custom': request.headers.value('x-custom'),
        };
        request.response.write('target');
        await request.response.close();
      });
      final origin = await _serve((request) async {
        request.response.statusCode = 302;
        request.response.headers.set(
          'location',
          'http://127.0.0.1:${target.port}/final',
        );
        await request.response.close();
      });
      final transport = _loopback({'127.0.0.1'});
      final result = await transport.get(
        _url(origin, '/start'),
        headers: const {
          'Authorization': 'Bearer secret-token-value',
          'X-Custom': 'private',
        },
      );
      expect(result.status, StreamFetchStatus.ok);
      expect(targetHeaders, isNotNull);
      expect(targetHeaders!['auth'], isNull);
      expect(targetHeaders!['custom'], isNull);
    });

    test('redirect to disallowed host is rejected without leaking secrets', () async {
      final server = await _serve((request) async {
        request.response.statusCode = 302;
        request.response.headers.set(
          'location',
          'http://localhost:${request.requestedUri.port}/elsewhere',
        );
        await request.response.close();
      });
      final transport = _loopback({'127.0.0.1'});
      const secret = 'Bearer very-secret-token';
      final result = await transport.get(
        _url(server, '/start'),
        headers: const {'Authorization': secret},
      );
      expect(result.status, StreamFetchStatus.blockedRedirect);
      expect(result.toString().contains('very-secret-token'), isFalse);
      expect(result.safeMessage.contains('very-secret-token'), isFalse);
    });

    test('templated POST encodes form values and JSON string values', () async {
      String? capturedBody;
      String? capturedType;
      final server = await _serve((request) async {
        capturedType = request.headers.contentType?.toString();
        capturedBody = await utf8.decoder.bind(request).join();
        request.response.write('accepted');
        await request.response.close();
      });
      final transport = _loopback({'127.0.0.1'});
      final form = await transport.postTemplate(
        uri: _url(server, '/submit'),
        bodyTemplate: 'name={{name}}&note={{note}}',
        variables: const {'name': 'a b&c', 'note': 'x=y'},
      );
      expect(form.status, StreamFetchStatus.ok);
      expect(capturedBody, 'name=a%20b%26c&note=x%3Dy');
      expect(capturedType, startsWith('application/x-www-form-urlencoded'));
      final json = await transport.postTemplate(
        uri: _url(server, '/submit'),
        bodyTemplate: '{"name":"{{name}}"}',
        variables: const {'name': 'a"b\nc'},
        contentType: 'application/json; charset=utf-8',
      );
      expect(json.status, StreamFetchStatus.ok);
      expect(capturedBody, '{"name":"a\\"b\\nc"}');
      expect(capturedType, startsWith('application/json'));
    });

    test('decompressed body size limit is enforced', () async {
      final big = utf8.encode('a' * 256);
      final server = await _serve((request) async {
        request.response.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
        request.response.add(gzip.encode(big));
        await request.response.close();
      });
      final transport = _loopback({'127.0.0.1'}, maxResponseBytes: 64);
      final result = await transport.get(_url(server, '/gzip'));
      expect(result.status, StreamFetchStatus.responseTooLarge);
    });

    test('timeout aborts a stalled response', () async {
      final release = Completer<void>();
      final server = await _serve((request) async {
        await release.future;
        request.response.write('late');
        await request.response.close();
      });
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      final transport = _loopback(
        {'127.0.0.1'},
        timeout: const Duration(milliseconds: 80),
      );
      final result = await transport.get(_url(server, '/slow'));
      expect(result.status, StreamFetchStatus.timeout);
    });

    test('cancellation returns promptly and closes active request', () async {
      final reached = Completer<void>();
      final release = Completer<void>();
      final server = await _serve((request) async {
        request.response.bufferOutput = false;
        request.response.write('chunk');
        await request.response.flush();
        if (!reached.isCompleted) reached.complete();
        await release.future;
        try {
          await request.response.close();
        } catch (_) {
          // Cancelled.
        }
      });
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      final transport = _loopback(
        {'127.0.0.1'},
        timeout: const Duration(seconds: 8),
      );
      final token = StreamRequestCancellation();
      final future = transport.get(_url(server, '/stream'), cancellation: token);
      await reached.future.timeout(const Duration(seconds: 2));
      token.cancel();
      final result = await future.timeout(const Duration(seconds: 2));
      expect(result.status, StreamFetchStatus.cancelled);
    });

    test('maxConcurrentRequests serializes loopback requests', () async {
      var active = 0;
      var peak = 0;
      final server = await _serve((request) async {
        active++;
        if (active > peak) peak = active;
        await Future<void>.delayed(const Duration(milliseconds: 80));
        active--;
        request.response.write('ok');
        await request.response.close();
      });
      final transport = _loopback(
        {'127.0.0.1'},
        maxConcurrentRequests: 1,
      );
      final results = await Future.wait([
        transport.get(_url(server, '/a')),
        transport.get(_url(server, '/b')),
        transport.get(_url(server, '/c')),
      ]);
      expect(results.every((r) => r.status == StreamFetchStatus.ok), isTrue);
      expect(peak, 1);
    });
  });

  group('repository GET redirect safety', () {
    test('repository fetch blocks A-B-A redirect chain before forbidden hits',
        () async {
      final aHits = <String, int>{};
      final bHits = <String, int>{};
      late HttpServer serverA;
      late HttpServer serverB;
      serverA = await _serve((request) async {
        final path = request.uri.path;
        aHits[path] = (aHits[path] ?? 0) + 1;
        if (path == '/repo/start') {
          request.response.statusCode = 302;
          request.response.headers.set(
            'location',
            'http://127.0.0.1:${serverB.port}/b',
          );
        } else if (path == '/repo/after') {
          request.response.write('after');
        } else {
          request.response.statusCode = 404;
        }
        await request.response.close();
      });
      serverB = await _serve((request) async {
        final path = request.uri.path;
        bHits[path] = (bHits[path] ?? 0) + 1;
        request.response.statusCode = 302;
        request.response.headers.set(
          'location',
          'http://127.0.0.1:${serverA.port}/repo/after',
        );
        await request.response.close();
      });
      final transport = _loopback({'127.0.0.1'});
      final fetcher = StreamTransportRepositoryFetcher(transport);
      final response = await fetcher.fetch(
        _url(serverA, '/repo/start'),
        maxBytes: 1024,
      );
      expect(response.ok, isFalse);
      expect(aHits['/repo/start'], 1);
      expect(aHits['/repo/after'] ?? 0, 0);
      expect(bHits.values.fold<int>(0, (sum, value) => sum + value), 0);

      final direct = await transport.getNoRedirect(_url(serverA, '/repo/start'));
      expect(direct.status, StreamFetchStatus.blockedRedirect);
      expect(aHits['/repo/start'], 2);
      expect(aHits['/repo/after'] ?? 0, 0);
      expect(bHits.values.fold<int>(0, (sum, value) => sum + value), 0);
      transport.close();
    });

    test('getNoRedirect blocks same-host, encoded, cross-port and credential hops',
        () async {
      final aHits = <String, int>{};
      final bHits = <String, int>{};
      var aForbidden = 0;
      var bTotal = 0;
      late HttpServer serverA;
      late HttpServer serverB;
      const allowedPaths = <String>{
        '/repo/same',
        '/repo/encoded',
        '/repo/port',
        '/repo/creds',
        '/repo/fetcher',
        '/repo/ok',
      };
      serverA = await _serve((request) async {
        final path = request.uri.path;
        aHits[path] = (aHits[path] ?? 0) + 1;
        if (!allowedPaths.contains(path)) aForbidden += 1;
        final next = switch (path) {
          '/repo/same' => '/other/target',
          '/repo/encoded' => '/repo/%2e%2e/other/secret.json',
          '/repo/port' => 'http://127.0.0.1:${serverB.port}/repo/port',
          '/repo/creds' => 'http://user:pass@127.0.0.1:${serverB.port}/repo/creds',
          '/repo/fetcher' => 'http://127.0.0.1:${serverB.port}/repo/fetcher',
          _ => null,
        };
        if (path == '/repo/ok') {
          request.response.write('ok');
        } else if (next != null) {
          request.response.statusCode = 302;
          request.response.headers.set('location', next);
        } else {
          request.response.statusCode = 404;
        }
        await request.response.close();
      });
      serverB = await _serve((request) async {
        bTotal += 1;
        bHits[request.uri.path] = (bHits[request.uri.path] ?? 0) + 1;
        request.response.write('forbidden');
        await request.response.close();
      });

      final transport = _loopback({'127.0.0.1'});
      for (final path in const <String>[
        '/repo/same',
        '/repo/encoded',
        '/repo/port',
        '/repo/creds',
      ]) {
        final result = await transport.getNoRedirect(_url(serverA, path));
        expect(result.status, StreamFetchStatus.blockedRedirect, reason: path);
        expect(result.response, isNull, reason: path);
      }
      final ok = await transport.getNoRedirect(_url(serverA, '/repo/ok'));
      expect(ok.status, StreamFetchStatus.ok);
      expect(utf8.decode(ok.response!.bodyBytes), 'ok');

      final fetcher = StreamTransportRepositoryFetcher(transport);
      final blocked = await fetcher.fetch(
        _url(serverA, '/repo/fetcher'),
        maxBytes: 1024,
      );
      expect(blocked.ok, isFalse);
      expect(blocked.failureCode, 'blockedRedirect');

      final credentials = await transport.getNoRedirect(
        Uri.parse('http://user:pass@127.0.0.1:${serverA.port}/repo/ok'),
      );
      expect(credentials.status, StreamFetchStatus.invalidRequest);
      expect(aHits['/repo/ok'], 1);
      expect(aHits['/other/target'] ?? 0, 0);
      expect(aHits['/repo/secret.json'] ?? 0, 0);
      expect(aForbidden, 0);
      expect(bTotal, 0);
      expect(bHits, isEmpty);
      transport.close();
    });

    test('getNoRedirect enforces decompression bomb and cancellation limits',
        () async {
      final hits = <String, int>{};
      final reached = Completer<void>();
      final server = await _serve((request) async {
        final path = request.uri.path;
        hits[path] = (hits[path] ?? 0) + 1;
        if (path == '/repo/bomb') {
          final compressed =
              gzip.encode(utf8.encode('{"value":"${'x' * 200000}"}'));
          request.response.headers.set('content-encoding', 'gzip');
          request.response.headers.contentType = ContentType.json;
          request.response.add(compressed);
        } else if (path == '/repo/slow') {
          if (!reached.isCompleted) reached.complete();
          await Future<void>.delayed(const Duration(milliseconds: 250));
          request.response.write('late');
        } else {
          request.response.statusCode = 404;
        }
        await request.response.close();
      });
      final transport = _loopback({'127.0.0.1'});
      final bomb = await transport.getNoRedirect(
        _url(server, '/repo/bomb'),
        maxBytes: 512,
      );
      expect(bomb.status, StreamFetchStatus.responseTooLarge);
      expect(hits['/repo/bomb'], 1);

      final token = StreamRequestCancellation();
      final pending = transport.getNoRedirect(
        _url(server, '/repo/slow'),
        cancellation: token,
      );
      await reached.future.timeout(const Duration(seconds: 2));
      token.cancel();
      final cancelled = await pending.timeout(const Duration(seconds: 2));
      expect(cancelled.status, StreamFetchStatus.cancelled);
      expect(hits['/repo/slow'], 1);
      transport.close();
    });
  });

  group('HLS parser', () {
    const mediaBase = 'https://cdn.example.com/vod/ep1/index.m3u8';
    const masterBase = 'https://cdn.example.com/vod/master.m3u8';

    HlsPlaylist parseMedia(String body, {HlsPlaylistLimits limits = const HlsPlaylistLimits()}) =>
        HlsPlaylistParser.parse(
          body,
          baseUri: Uri.parse(mediaBase),
          limits: limits,
        );

    HlsPlaylist parseMaster(String body, {HlsPlaylistLimits limits = const HlsPlaylistLimits()}) =>
        HlsPlaylistParser.parse(
          body,
          baseUri: Uri.parse(masterBase),
          limits: limits,
        );

    test('rejects missing header, html, invalid utf8 content and live/event VOD', () {
      expect(
        () => parseMedia('<html></html>'),
        throwsA(isA<HlsPlaylistException>().having(
          (e) => e.reason, 'reason', HlsPlaylistError.invalidHeader,
        )),
      );
      for (final body in [
        '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\nseg.ts\n',
        '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-PLAYLIST-TYPE:EVENT\n#EXT-X-ENDLIST\n#EXTINF:4,\nseg.ts\n',
        '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-PLAYLIST-TYPE:LIVE\n#EXTINF:4,\nseg.ts\n',
      ]) {
        expect(
          () => parseMedia(body),
          throwsA(isA<HlsPlaylistException>().having(
            (e) => e.reason, 'reason', HlsPlaylistError.notVod,
          )),
        );
      }
    });

    test('ignores unknown and unsupported tags per RFC 8216', () {
      for (final tag in [
        '#EXT-X-DEFINE:NAME="x",VALUE="y"',
        '#EXT-X-CONTENT-STEERING:SERVER-URI="https://evil.example/steer"',
        '#EXT-X-SESSION-KEY:METHOD=AES-128,URI="https://cdn.example.com/k"',
        '#EXT-X-PRELOAD-HINT:TYPE=PART,URI="p"',
        '#EXT-X-SERVER-CONTROL:CAN-BLOCK-RELOAD=YES',
        '#EXT-X-UNKNOWN-TAG:VALUE=1',
      ]) {
        final playlist = parseMedia(
          '#EXTM3U\n$tag\n#EXT-X-TARGETDURATION:4\n'
          '#EXTINF:4,\nseg.ts\n#EXT-X-ENDLIST\n',
        );
        expect(playlist.isVod, isTrue, reason: tag);
        expect(playlist.segments, hasLength(1), reason: tag);
        expect(playlist.keys, isEmpty, reason: tag);
      }
    });

    test('accepts legacy EXT-X-ALLOW-CACHE tag', () {
      final playlist = parseMedia(
        '#EXTM3U\n'
        '#EXT-X-ALLOW-CACHE:YES\n'
        '#EXT-X-TARGETDURATION:4\n'
        '#EXTINF:4,\n'
        'seg.ts\n'
        '#EXT-X-ENDLIST\n',
      );
      expect(playlist.isVod, isTrue);
      expect(playlist.segments, hasLength(1));
      expect(
        () => parseMedia(
          '#EXTM3U\n'
          '#EXT-X-ALLOW-CACHE:MAYBE\n'
          '#EXT-X-TARGETDURATION:4\n'
          '#EXT-X-ENDLIST\n',
        ),
        throwsA(isA<HlsPlaylistException>().having(
          (e) => e.reason, 'reason', HlsPlaylistError.invalidAttribute,
        )),
      );
    });

    test('parses VOD media segments, init map, keys, ranges and relative URIs', () {
      final playlist = parseMedia(
        '\uFEFF#EXTM3U\r\n'
        '#EXT-X-VERSION:7\r\n'
        '#EXT-X-TARGETDURATION:6\r\n'
        '#EXT-X-MEDIA-SEQUENCE:10\r\n'
        '#EXT-X-PLAYLIST-TYPE:VOD\r\n'
        '#EXT-X-KEY:METHOD=AES-128,URI="keys/k1.key",IV=0x000102030405060708090A0B0C0D0E0F\r\n'
        '#EXT-X-MAP:URI="init.mp4",BYTERANGE="100@0"\r\n'
        '#EXT-X-BYTERANGE:200@100\r\n'
        '#EXTINF:5.5,Episode 1\r\n'
        'seg-1.m4s\r\n'
        '#EXT-X-DISCONTINUITY\r\n'
        '#EXT-X-KEY:METHOD=NONE\r\n'
        '#EXTINF:6.0,\r\n'
        'sub/../seg-2.m4s?x=1\r\n'
        '#EXT-X-ENDLIST\r\n',
      );
      expect(playlist.kind, HlsPlaylistKind.media);
      expect(playlist.isVod, isTrue);
      expect(playlist.targetDuration, 6);
      expect(playlist.mediaSequence, 10);
      expect(playlist.segments, hasLength(2));
      final first = playlist.segments.first;
      expect(first.uri.toString(), 'https://cdn.example.com/vod/ep1/seg-1.m4s');
      expect(first.durationSeconds, 5.5);
      expect(first.title, 'Episode 1');
      expect(first.byteRange?.length, 200);
      expect(first.byteRange?.offset, 100);
      expect(first.discontinuity, isFalse);
      expect(first.initSection?.uri.toString(), 'https://cdn.example.com/vod/ep1/init.mp4');
      expect(first.initSection?.byteRange?.length, 100);
      expect(first.key?.method, HlsKeyMethod.aes128);
      expect(first.key?.uri.toString(), 'https://cdn.example.com/vod/ep1/keys/k1.key');
      expect(first.key?.iv, '000102030405060708090a0b0c0d0e0f');
      final second = playlist.segments[1];
      expect(second.uri.toString(), 'https://cdn.example.com/vod/ep1/seg-2.m4s?x=1');
      expect(second.discontinuity, isTrue);
      expect(second.key, isNull);
      expect(playlist.keys, hasLength(2));
      expect(playlist.initSections, hasLength(1));
    });

    test('parses master variants, subtitles and i-frame variants', () {
      final playlist = parseMaster(
        '#EXTM3U\n'
        '#EXT-X-VERSION:6\n'
        '#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="中文",LANGUAGE="zh",URI="sub/zh.m3u8",DEFAULT=YES,FORCED=NO\n'
        '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="Main",URI="audio/main.m3u8"\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=800000,AVERAGE-BANDWIDTH=700000,RESOLUTION=640x360,CODECS="avc1.4d401e,mp4a.40.2",AUDIO="aud",SUBTITLES="subs"\n'
        '360p/index.m3u8\n'
        '#EXT-X-I-FRAME-STREAM-INF:BANDWIDTH=100000,URI="iframe/index.m3u8"\n',
      );
      expect(playlist.kind, HlsPlaylistKind.master);
      expect(playlist.variants, hasLength(2));
      expect(playlist.variants[0].bandwidth, 800000);
      expect(playlist.variants[0].resolution, '640x360');
      expect(playlist.variants[0].audioGroup, 'aud');
      expect(playlist.variants[0].subtitleGroup, 'subs');
      expect(playlist.variants[0].uri.toString(), 'https://cdn.example.com/vod/360p/index.m3u8');
      expect(playlist.variants[1].isIFrameOnly, isTrue);
      expect(playlist.renditions, hasLength(2));
      expect(playlist.subtitleRenditions.single.name, '中文');
      expect(playlist.subtitleRenditions.single.uri.toString(), 'https://cdn.example.com/vod/sub/zh.m3u8');
    });

    test('rejects relative URI escapes, dangerous schemes, cross-origin and downgrade', () {
      for (final uri in [
        'https://evil.example/seg.ts',
        '//evil.example/seg.ts',
        'data:text/plain,x',
        'file:///etc/passwd',
        'javascript:alert(1)',
        'seg%2e%2e/other.ts',
        'seg%2f..%2fother.ts',
        'seg%5cother.ts',
        'https://user:pass@cdn.example.com/seg.ts',
        'seg\\other.ts',
        'seg\tother.ts',
      ]) {
        expect(
          () => parseMedia(
            '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\n$uri\n#EXT-X-ENDLIST\n',
          ),
          throwsA(isA<HlsPlaylistException>()),
          reason: uri,
        );
      }
    });

    test('allows encoded slashes and dots in segment query parameters', () {
      final playlist = parseMedia(
        '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\n'
        'proxy?url=https%3A%2F%2Fcdn.example.com%2Fv%2Fseg.ts%3Ftoken%3D1%2E0\n'
        '#EXT-X-ENDLIST\n',
      );
      expect(playlist.segments, hasLength(1));
      expect(
        playlist.segments.single.uri.toString(),
        'https://cdn.example.com/vod/ep1/proxy?url=https%3A%2F%2Fcdn.example.com%2Fv%2Fseg.ts%3Ftoken%3D1.0',
      );
      expect(
        () => parseMedia(
          '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\n'
          'proxy/seg%2et%3F/other.ts\n#EXT-X-ENDLIST\n',
        ),
        throwsA(isA<HlsPlaylistException>().having(
          (e) => e.reason, 'reason', HlsPlaylistError.invalidUri,
        )),
      );
    });

    test('allows ordinary spaces in segment URIs and reports invalidUri subcodes', () {
      final spaced = parseMedia(
        '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\nseg 1.ts?x=a b\n#EXT-X-ENDLIST\n',
      );
      final spacedUri = spaced.segments.single.uri;
      expect(spacedUri.toString(), contains('seg%201.ts'));
      expect(spacedUri.toString(), contains('x=a%20b'));
      expect(spacedUri.toString().contains(' '), isFalse);

      Matcher invalidUriDetail(String code) =>
          throwsA(isA<HlsPlaylistException>()
              .having((e) => e.reason, 'reason', HlsPlaylistError.invalidUri)
              .having((e) => e.detail, 'detail', code));

      expect(
        () => parseMedia(
          '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\n   \n#EXT-X-ENDLIST\n',
        ),
        invalidUriDetail('empty'),
      );
      expect(
        () => parseMedia(
          '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\n${'a' * 200}\n#EXT-X-ENDLIST\n',
          limits: const HlsPlaylistLimits(maxUriLength: 64),
        ),
        invalidUriDetail('too_long'),
      );
      expect(
        () => parseMedia(
          '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\nseg\tother.ts\n#EXT-X-ENDLIST\n',
        ),
        invalidUriDetail('ctrl_char'),
      );
      expect(
        () => parseMedia(
          '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\n #frag\n#EXT-X-ENDLIST\n',
        ),
        invalidUriDetail('empty'),
      );
      final fragment = parseMedia(
        '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\nseg.ts#frag\n#EXT-X-ENDLIST\n',
      );
      expect(
        fragment.segments.single.uri.toString(),
        'https://cdn.example.com/vod/ep1/seg.ts',
      );
      expect(
        () => parseMedia(
          '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\nseg%2e%2e/other.ts\n#EXT-X-ENDLIST\n',
        ),
        invalidUriDetail('traversal'),
      );
      expect(
        () => HlsPlaylistParser.parse(
          '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\nhttp://cdn.example.com:0/seg.ts\n#EXT-X-ENDLIST\n',
          baseUri: Uri.parse('http://cdn.example.com/vod/ep1/index.m3u8'),
        ),
        invalidUriDetail('bad_port'),
      );
      expect(
        () => HlsPlaylistParser.parse(
          '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\nhttp:///seg.ts\n#EXT-X-ENDLIST\n',
          baseUri: Uri.parse('http://cdn.example.com/vod/ep1/index.m3u8'),
        ),
        anyOf(invalidUriDetail('bad_host'), invalidUriDetail('parse_fail')),
      );
    });

    test('cross-origin absolute URI is rejected unless explicitly allowlisted', () {
      const body = '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\nhttps://cdn2.example.com/seg.ts\n#EXT-X-ENDLIST\n';
      expect(
        () => parseMedia(body),
        throwsA(isA<HlsPlaylistException>().having(
          (e) => e.reason, 'reason', HlsPlaylistError.uriOutOfBounds,
        )),
      );
      final allowed = HlsPlaylistParser.parse(
        body,
        baseUri: Uri.parse(mediaBase),
        allowedHosts: const {'cdn.example.com', 'cdn2.example.com'},
      );
      expect(
        allowed.segments.single.uri.toString(),
        'https://cdn2.example.com/seg.ts',
      );
    });

    test('rejects downgrade URI and malformed attributes', () {
      final base = Uri.parse(mediaBase);
      expect(
        () => HlsPlaylistParser.parse(
          '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\nhttp://cdn.example.com/seg.ts\n#EXT-X-ENDLIST\n',
          baseUri: base,
        ),
        throwsA(isA<HlsPlaylistException>().having(
          (e) => e.reason, 'reason', HlsPlaylistError.schemeDowngrade,
        )),
      );
      expect(
        () => parseMaster(
          '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH="bad\n720p.m3u8\n',
        ),
        throwsA(isA<HlsPlaylistException>()),
      );
    });

    test('rejects invalid key, map, byte range and EXTINF', () {
      final cases = <String>[
        '#EXT-X-KEY:METHOD=NONE,URI="k.key"',
        '#EXT-X-KEY:METHOD=UNKNOWN,URI="k.key"',
        '#EXT-X-KEY:METHOD=AES-128',
        '#EXT-X-KEY:METHOD=AES-128,URI="k.key",KEYFORMAT="com.widevine"',
        '#EXT-X-KEY:METHOD=AES-128,URI="k.key",IV=0x1234',
        '#EXT-X-MAP:URI="https://evil.example/init.mp4"',
        '#EXT-X-MAP:BYTERANGE="10@0"',
        '#EXTINF:0,',
        '#EXTINF:-1,',
        '#EXTINF:1.0',
      ];
      for (final line in cases) {
        final needsSegment = line.startsWith('#EXT-X-KEY') || line.startsWith('#EXT-X-MAP');
        final suffix = needsSegment
            ? '#EXTINF:4,\nseg.ts\n'
            : line.startsWith('#EXTINF') ? 'seg.ts\n' : '';
        final body = '#EXTM3U\n#EXT-X-TARGETDURATION:4\n$line\n$suffix'
            '#EXT-X-ENDLIST\n';
        expect(
          () => parseMedia(body),
          throwsA(isA<HlsPlaylistException>()),
          reason: line,
        );
      }
    });

    test('enforces segment, variant, line and dangling limits', () {
      final tooManySegments = '#EXTM3U\n#EXT-X-TARGETDURATION:4\n'
          '#EXTINF:4,\na.ts\n#EXTINF:4,\nb.ts\n#EXT-X-ENDLIST\n';
      expect(
        () => parseMedia(
          tooManySegments,
          limits: const HlsPlaylistLimits(maxSegments: 1),
        ),
        throwsA(isA<HlsPlaylistException>().having(
          (e) => e.reason, 'reason', HlsPlaylistError.tooManySegments,
        )),
      );
      final tooManyVariants = '#EXTM3U\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=1\na.m3u8\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=2\nb.m3u8\n';
      expect(
        () => parseMaster(
          tooManyVariants,
          limits: const HlsPlaylistLimits(maxVariants: 1),
        ),
        throwsA(isA<HlsPlaylistException>().having(
          (e) => e.reason, 'reason', HlsPlaylistError.tooManyVariants,
        )),
      );
      expect(
        () => parseMedia(
          '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\n#EXT-X-ENDLIST\n',
        ),
        throwsA(isA<HlsPlaylistException>().having(
          (e) => e.reason, 'reason', HlsPlaylistError.danglingTag,
        )),
      );
      expect(
        () => parseMedia(
          '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-ENDLIST\n#EXT-X-VERY-LONG-UNKNOWN:${'x' * 200}\n',
          limits: const HlsPlaylistLimits(maxLineLength: 100),
        ),
        throwsA(isA<HlsPlaylistException>().having(
          (e) => e.reason, 'reason', HlsPlaylistError.lineTooLong,
        )),
      );
    });

    test('rejects self-referencing or duplicate variants and wrong playlist kind', () {
      expect(
        () => parseMaster(
          '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nmaster.m3u8\n',
        ),
        throwsA(isA<HlsPlaylistException>().having(
          (e) => e.reason, 'reason', HlsPlaylistError.playlistLoop,
        )),
      );
      expect(
        () => parseMaster(
          '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\na.m3u8\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=2\na.m3u8\n',
        ),
        throwsA(isA<HlsPlaylistException>().having(
          (e) => e.reason, 'reason', HlsPlaylistError.duplicateVariant,
        )),
      );
      expect(
        () => parseMedia(
          '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-STREAM-INF:BANDWIDTH=1\na.m3u8\n',
        ),
        throwsA(isA<HlsPlaylistException>()),
      );
      expect(
        () => parseMaster(
          '#EXTM3U\n#EXTINF:4,\nseg.ts\n',
        ),
        throwsA(isA<HlsPlaylistException>()),
      );
    });
  });

  group('HLS VOD loader', () {
    test('follows master to selected media over loopback and enforces depth', () async {
      final server = await _serve((request) async {
        final path = request.uri.path;
        if (path == '/master.m3u8') {
          request.response.headers.contentType = ContentType('application', 'vnd.apple.mpegurl');
          request.response.write(
            '#EXTM3U\n'
            '#EXT-X-STREAM-INF:BANDWIDTH=100\nlow/index.m3u8\n'
            '#EXT-X-STREAM-INF:BANDWIDTH=200\nhigh/index.m3u8\n',
          );
        } else if (path == '/high/index.m3u8') {
          request.response.headers.contentType = ContentType('application', 'vnd.apple.mpegurl');
          request.response.write(
            '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-ENDLIST\n'
            '#EXTINF:4,\nseg.ts\n',
          );
        } else if (path == '/nested.m3u8') {
          request.response.headers.contentType = ContentType('application', 'vnd.apple.mpegurl');
          request.response.write(
            '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=100\nmaster.m3u8\n',
          );
        } else {
          request.response.statusCode = 404;
        }
        await request.response.close();
      });
      final transport = _loopback({'127.0.0.1'});
      final loader = HlsVodLoader(transport);
      final loaded = await loader.load(_url(server, '/master.m3u8'));
      expect(loaded.master?.variants, hasLength(2));
      expect(loaded.variant?.bandwidth, 200);
      expect(loaded.playlist.kind, HlsPlaylistKind.media);
      expect(loaded.playlist.segments.single.uri.toString(),
          _url(server, '/high/seg.ts').toString());
      await expectLater(
        loader.load(_url(server, '/nested.m3u8')),
        throwsA(isA<HlsPlaylistException>()),
      );
      transport.close();
    });
  });
}
