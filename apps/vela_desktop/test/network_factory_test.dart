import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_source_probe_pool.dart';
import 'package:vela_desktop/src/media/stream_source_health_store.dart';
import 'package:vela_desktop/src/quality/network_settings.dart';
import 'package:vela_desktop/src/quality/vela_http_client_factory.dart';
import 'package:vela_desktop/src/quality/windows_proxy_resolver.dart';

void main() {
  late VelaNetworkSettingsStore settings;
  setUp(() {
    final previous = VelaNetworkSettingsStore.instance;
    settings = VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
      persistToDisk: false,
    );
    addTearDown(() {
      VelaNetworkSettingsStore.instance = previous;
      settings.dispose();
    });
  });
  test('revision switches system, direct and custom and respects changed bypass ports', () async {
    final servers = <HttpServer>[];
    for (final name in ['origin', 'system', 'custom']) {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      servers.add(server);
      addTearDown(() => server.close(force: true));
      server.listen((request) {
        request.response.statusCode = 503;
        request.response.write(name);
        request.response.close();
      });
    }
    var bypass = '';
    final resolver = WindowsProxyResolver(
      isWindowsOverride: true,
      registryReader: () async => WindowsRegistryProxySettings(
        proxyEnable: true,
        proxyServer: '127.0.0.1:${servers[1].port}',
        proxyOverride: bypass,
      ),
    );
    final client = VelaHttpClientFactory.create(resolver: resolver);
    addTearDown(client.close);
    final uri = Uri.parse('http://127.0.0.1:${servers.first.port}/');
    Future<String> read() async => (await client.get(uri)).body;
    expect(await read(), 'system');
    bypass = '127.*:${uri.port + 1}';
    expect(await read(), 'system');
    bypass = '127.*:${uri.port}';
    expect(await read(), 'origin');
    await settings.update(
      const VelaNetworkSettings(proxyMode: VelaProxyMode.direct),
    );
    bypass = '';
    expect(await read(), 'origin');
    final proxy = 'http://127.0.0.1:${servers.last.port}';
    await settings.update(
      VelaNetworkSettings(
        proxyMode: VelaProxyMode.custom,
        customProxyUrl: proxy,
      ),
    );
    expect(await read(), 'custom');
    expect(ProxyHealthGuard.unavailable(Uri.parse(proxy)), isFalse);
  });
  test('PAC is identified without fetching a script', () async {
    final resolver = WindowsProxyResolver(
      isWindowsOverride: true,
      registryReader: () async => WindowsProxyResolver.parseRegQueryOutput(
        'AutoConfigURL REG_SZ https://pac.example.org/proxy.pac',
      ),
    );
    final resolved = await resolver.resolve();
    expect(resolved.pacUrl?.host, 'pac.example.org');
    expect(resolved.hasError, isTrue);
  });
  test(
    'silent CONNECT trips only after the loopback proxy itself times out',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      var sockets = 0;
      server.listen((s) {
        sockets++;
        s.listen((_) {}, onDone: s.destroy, onError: (Object _) => s.destroy());
      });
      final proxy = Uri.parse('http://127.0.0.1:${server.port}');
      await settings.update(
        VelaNetworkSettings(
          proxyMode: VelaProxyMode.custom,
          customProxyUrl: proxy.toString(),
        ),
      );
      final client = VelaHttpClientFactory.create();
      addTearDown(client.close);
      for (var i = 0; i < 2; i++) {
        await expectLater(
          client
              .get(Uri.parse('https://example.org/'))
              .timeout(const Duration(seconds: 3)),
          throwsA(isA<ProxyUnavailable>()),
        );
      }
      expect(sockets, 2);
      expect(ProxyHealthGuard.unavailable(proxy), isTrue);
    },
  );

  test(
    'dead loopback proxy breaks across transports without poisoning health',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final proxy = Uri.parse('http://127.0.0.1:${server.port}');
      await server.close();
      await settings.update(
        VelaNetworkSettings(
          proxyMode: VelaProxyMode.custom,
          customProxyUrl: proxy.toString(),
        ),
      );
      final transport = StreamTransport(
        allowedHosts: {'example.org'},
        addressPolicy: const StreamAddressPolicy.desktop(),
      );
      addTearDown(transport.close);
      final uri = Uri.parse('https://example.org/');
      final health = StreamSourceHealthStore()
        ..record('a', succeeded: true, elapsedMs: 3);
      final result = await transport.get(uri);
      expect(result.proxyUnavailable, isTrue);
      expect(ProxyHealthGuard.unavailable(proxy), isTrue);
      final pool = const StreamSourceProbePool();
      final statuses = await pool.checkHealth({
        'a': uri,
      }, cancellation: StreamRequestCancellation());
      expect(statuses['a']!.status, isNot(SourceHealth.dead));
      health.record('a', succeeded: false, elapsedMs: 4000);
      expect(health.read('a').attempts, 1);
      await settings.update(
        const VelaNetworkSettings(proxyMode: VelaProxyMode.direct),
      );
      expect(ProxyHealthGuard.unavailable(proxy), isFalse);
    },
  );
}
