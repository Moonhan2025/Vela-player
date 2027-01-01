import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_repository_index.dart';
import 'package:vela_desktop/src/media/stream_source_probe_pool.dart';
import 'package:vela_desktop/src/quality/windows_proxy_resolver.dart';

void main() {
  test('repository HTTPS uses configured proxy after checking all target addresses', () async {
    final proxy = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(proxy.close);
    final hits = <String>[];
    final tls = <int>[];
    proxy.listen((socket) {
      var connected = false;
      var header = '';
      socket.listen((data) {
        if (connected) {
          tls.addAll(data);
          socket.destroy();
          return;
        }
        header += String.fromCharCodes(data);
        if (!header.contains('\r\n\r\n')) return;
        hits.add(header.split('\r\n').first);
        connected = true;
        socket.write('HTTP/1.1 200 Connection Established\r\n\r\n');
      }, onError: (Object _) => socket.destroy());
    });
    var addresses = [InternetAddress('8.8.8.8')];
    final client = StreamTransport(
      allowedHosts: {'rules.example.test'},
      resolveHostForTesting: (_) async => addresses,
      resolveProxyForTesting: () async => ResolvedProxy(
        source: ProxyResolutionSource.windowsRegistry,
        proxyUri: Uri.parse('http://127.0.0.1:${proxy.port}'),
        displayLabel: 'fixture',
        diagnosticMode: DiagnosticProxyMode.system,
      ),
      timeout: const Duration(seconds: 2),
    );
    addTearDown(client.close);
    final fetcher = StreamTransportRepositoryFetcher(client);
    Future<StreamRepositoryFetchResponse> fetch() =>
        fetcher.fetch(Uri.parse('https://rules.example.test/index.json'), maxBytes: 128);
    await fetch();
    expect(tls, contains(22));
    expect(String.fromCharCodes(tls), contains('rules.example.test'));
    expect(hits.single, 'CONNECT 8.8.8.8:443 HTTP/1.1');
    for (final ip in ['127.0.0.1', '10.0.0.1', '169.254.169.254', '::1', 'fc00::1']) {
      addresses = [InternetAddress('8.8.8.8'), InternetAddress(ip)];
      expect((await fetch()).failureCode, 'blockedAddress');
    }
    expect(hits, hasLength(1));
    addresses = [InternetAddress('198.18.0.8'), InternetAddress('fdfe:dcba:9876::b1')];
    await fetch();
    expect(hits.last, 'CONNECT rules.example.test:443 HTTP/1.1');
    for (final raw in ['10.1.2.3', 'fd00::1', 'fe80::1', '127.0.0.1', '::1']) {
      addresses = [InternetAddress('198.18.0.8'), InternetAddress(raw)];
      expect((await fetch()).failureCode, 'blockedAddress');
    }
    expect(hits, hasLength(2));
  });

  test('local health checks forward proxy resolver and reject numeric hosts', () async {
    var calls = 0;
    final pool = StreamSourceProbePool(
      resolveProxyForTesting: () async {
        calls++;
        return ResolvedProxy.direct;
      },
    );
    await pool.checkHealth({
      'domain': Uri.parse('https://localhost/'),
      'ip': Uri.parse('https://127.0.0.1/'),
      'numeric': Uri.parse('https://2130706433/'),
      'hex': Uri.parse('https://0x7f000001/'),
    }, cancellation: StreamRequestCancellation());
    expect(calls, 1);
  });
}
