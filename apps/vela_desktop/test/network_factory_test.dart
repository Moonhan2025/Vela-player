import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/app/release_update_check.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/webview_media_sniffer.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_media_lease.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_range_lease.dart';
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
  test('stream route defaults, round trips and increments revision', () async {
    for (final json in [
      <String, Object?>{},
      {'streamRuleProxyMode': 'unknown'},
    ]) {
      expect(
        VelaNetworkSettings.fromJson(json).streamRuleProxyMode,
        StreamRuleProxyMode.followGlobal,
      );
    }
    final next = settings.value.copyWith(
      streamRuleProxyMode: StreamRuleProxyMode.direct,
    );
    expect(next, isNot(settings.value));
    expect(VelaNetworkSettings.fromJson(next.toJson()), next);
    final before = settings.revision;
    await settings.update(next);
    expect(settings.revision, before + 1);
  });

  for (final mode in [VelaProxyMode.system, VelaProxyMode.custom]) {
    test('stream direct isolates probes, leases and WebView from ${mode.name}', () async {
      final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => proxy.close(force: true));
      final paths = <String>[];
      proxy.listen((request) {
        paths.add(request.uri.path);
        request.response.write('[]');
        request.response.close();
      });
      final endpoint = '127.0.0.1:${proxy.port}';
      final resolver = WindowsProxyResolver(
        isWindowsOverride: true,
        registryReader: () async => WindowsRegistryProxySettings(
          proxyEnable: true,
          proxyServer: endpoint,
          proxyOverride: '',
        ),
      );
      final global = VelaNetworkSettings(
        proxyMode: mode,
        customProxyUrl: 'http://$endpoint',
      );
      await settings.update(global);
      final url = Uri.parse('https://fixture.example/index.m3u8');
      final sniff = WebViewSniffRequest(sessionId: 's', url: url);
      expect(sniff.toChannelArguments()['proxyMode'], mode.name);
      var resolutions = 0;
      var lookups = 0;
      Future<ResolvedProxy> resolve() async {
        resolutions++;
        return resolver.resolveFromSettings();
      }

      final transport = StreamTransport(
        allowedHosts: {url.host},
        addressPolicy: const StreamAddressPolicy.desktop(),
        resolveProxyForTesting: resolve,
        resolveHostForTesting: (_) async {
          lookups++;
          return [InternetAddress.loopbackIPv4];
        },
      );
      addTearDown(transport.close);
      await settings.update(
        global.copyWith(streamRuleProxyMode: StreamRuleProxyMode.direct),
      );
      for (final args in [
        sniff.toChannelArguments(),
        WebViewPageRequest(sessionId: 'p', url: url).toChannelArguments(),
      ]) {
        expect(args['proxyMode'], 'direct');
        expect(args.containsKey('proxyUrl'), isFalse);
      }
      final bangumi = ProxyAwareHttpClientProvider(
        resolve: () => resolver.resolveFromSettings(),
      );
      addTearDown(bangumi.close);
      await (await bangumi.acquire()).get(
        Uri.parse('http://fixture.example/bangumi'),
      );
      await ReleaseUpdateChecker(
        proxyResolver: resolver,
        baseUrl: 'http://fixture.example',
      ).checkForUpdate();
      expect(paths, ['/bangumi', endsWith('/releases')]);

      // Direct requests must reach local address validation before any socket.
      expect(
        (await transport.get(url)).status,
        StreamFetchStatus.blockedAddress,
      );
      final ranges = StreamRangeLeaseManager(transport: transport);
      addTearDown(ranges.close);
      await expectLater(
        ranges.open(sourceUri: url.resolve('video.mp4')),
        throwsA(isA<StreamRangeLeaseException>()),
      );
      await expectLater(
        StreamMediaLease.start(transport: transport, sourceUri: url),
        throwsA(isA<StreamMediaLeaseException>()),
      );
      expect(lookups, greaterThanOrEqualTo(3));
      Future<void> probe() async {
        await StreamSourceProbePool(resolveProxyForTesting: resolve)
            .checkHealth({
              'probe': Uri.parse('https://localhost/'),
            }, cancellation: StreamRequestCancellation());
      }

      await probe();
      expect(resolutions, 0);
      await transport.getNoRedirect(url);
      expect(
        resolutions,
        1,
        reason: 'repository still resolves the global proxy',
      );
      await settings.update(global);
      await probe();
      expect(
        resolutions,
        2,
        reason: 'health probe follows the restored global route',
      );
      expect(sniff.toChannelArguments()['proxyMode'], mode.name);
      expect(
        (await transport.get(url)).status,
        StreamFetchStatus.blockedAddress,
      );
      await settings.setProxyMode(VelaProxyMode.direct);
      expect(sniff.toChannelArguments()['proxyMode'], 'direct');
      expect(
        (await transport.get(url)).status,
        StreamFetchStatus.blockedAddress,
      );
    });
  }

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
    expect(await read(), 'origin');
    expect((await client.get(Uri.parse('http://fixture.example/'))).body, 'system');
    bypass = '127.*:${uri.port + 1}';
    expect(await read(), 'origin');
    expect((await client.get(Uri.parse('http://fixture.example/'))).body, 'system');
    bypass = 'fixture.example:80';
    final resolved = await resolver.resolveFromSettings();
    expect(resolved.findProxyString(Uri.parse('http://fixture.example/')), 'DIRECT');
    expect(resolved.findProxyString(Uri.parse('http://fixture.example:8080/')), startsWith('PROXY '));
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
    expect(await read(), 'origin');
    expect((await client.get(Uri.parse('http://fixture.example/'))).body, 'custom');
    final local = VelaHttpClientFactory.create(bypassLoopback: true);
    addTearDown(local.close);
    expect((await local.get(uri)).body, 'origin');
    expect(
      (await local.get(Uri.parse('http://fixture.example/'))).body,
      'custom',
    );
    expect(ProxyHealthGuard.unavailable(Uri.parse(proxy)), isFalse);
  });
  test('rejects proxy credentials, migrates disk, fails before WebView invocation', () async {
    final root = await Directory.systemTemp.createTemp();
    addTearDown(() => root.delete(recursive: true));
    final file = File('${root.path}/network.json');
    const raw = 'http://viewer:fixturePassword@proxy.example:8080';
    const unsafe = VelaNetworkSettings(proxyMode: VelaProxyMode.custom, customProxyUrl: raw);
    final store = VelaNetworkSettingsStore(filePath: file.path);
    addTearDown(store.dispose);
    expect(unsafe.toJson().toString(), isNot(contains('fixturePassword')));
    await expectLater(store.update(unsafe), throwsArgumentError);
    expect(await file.exists(), isFalse);
    await file.writeAsString('{"proxyMode":"custom","customProxyUrl":"$raw"}');
    await store.load();
    expect(store.value.customProxyUrl, isEmpty);
    expect(await file.readAsString(), isNot(contains('viewer')));
    expect(await file.readAsString(), isNot(contains('fixturePassword')));
    final old = VelaNetworkSettingsStore.instance;
    VelaNetworkSettingsStore.instance = store;
    addTearDown(() => VelaNetworkSettingsStore.instance = old);
    final url = Uri.parse('https://fixture.example/path');
    final request = WebViewSniffRequest(sessionId: 'test', url: url);
    final page = WebViewPageRequest(sessionId: 'test', url: url);
    final sniffer = MethodChannelWebViewSniffer();
    addTearDown(sniffer.dispose);
    expect((await sniffer.sniff(request)).errorCode, 'invalid_proxy');
    expect((await sniffer.capturePage(page)).errorCode, 'invalid_proxy');
    await store.setCustomProxyUrl('http://proxy.example:8080');
    for (final args in [request.toChannelArguments(), page.toChannelArguments()]) {
      expect(args['proxyUrl'], 'http://proxy.example:8080');
      expect(args.toString(),isNot(contains('fixturePassword')));
    }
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
        resolveHostForTesting: (_) async => [InternetAddress('8.8.8.8')],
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
