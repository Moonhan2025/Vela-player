import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/quality/network_settings.dart';

void main() {
  testWidgets('B6-I02/I05/I10 configured origin cannot hedge or survive switch', (tester) async {
    final old = VelaNetworkSettingsStore.instance;
    addTearDown(() => VelaNetworkSettingsStore.instance = old);
    final settings = VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(persistToDisk: false);
    await settings.setBangumiBaseUrl('https://api.bgm.tv');
    final log = <Uri>[];
    final gate = Completer<http.Response>();
    final store = BangumiDiscoveryStore(
      client: HttpBangumiSearchClient(
        client: MockClient((r) async {
          log.add(r.url);
          return gate.future;
        }),
      ),
    );
    final pending = store.refreshEpisodeCatalog(12);
    await tester.pump();
    await tester.pump(const Duration(seconds: 6));
    expect(log.single.host, 'api.bgm.tv');
    await settings.setBangumiBaseUrl('https://mirror.example.test/custom');
    await tester.pump();
    expect((await pending).issue, BangumiFetchIssue.cancelled);
    gate.complete(http.Response('{"total":1,"data":[{"id":123,"type":0,"sort":1}]}', 200));
    await tester.pump();
    expect(await store.readCachedEpisodeCatalog(12), isNull);
    expect(log, hasLength(1));
  });

  for (final base in ['https://api.bgm.tv', 'https://mirror.test:8443/prefix']) {
    test('B6-I04 explicit $base cannot redirect or hedge', () async {
      final uris = <Uri>[];
      final redirects = <bool>[];
      final client = HttpBangumiSearchClient(
        baseUrl: base,
        client: MockClient((r) async {
          uris.add(r.url);
          redirects.add(r.followRedirects);
          return http.Response('', 302, headers: {'location': 'https://next.bgm.tv/'});
        }),
      );
      await client.fetchEpisodeCatalog(12);
      expect(uris.single.toString(), startsWith('$base/v0/episodes?'));
      expect(redirects.single, isFalse);
    });
  }
  test('B6-I09 broken configuration stays isolated', () {
    final settings = VelaNetworkSettings.fromJson({'bangumiBaseUrl': 'bad url'});
    expect(settings.effectiveBangumiBaseUrl, isNot(VelaNetworkSettings.defaultBangumiBaseUrl));
  });

  test('B6-I07 custom path confines probes, feeds and external images', () async {
    final original = VelaNetworkSettingsStore.instance;
    addTearDown(() => VelaNetworkSettingsStore.instance = original);
    final settings = VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(persistToDisk: false);
    await settings.setBangumiBaseUrl('https://mirror.example.test:8443/path');
    final log = <Uri>[];
    final client = HttpBangumiSearchClient(
      client: MockClient((r) async {
        log.add(r.url);
        if (r.url.path.endsWith('episodes')) return http.Response('', 503);
        const items = '[{"id":12,"type":2,"name":"Show","images":{"large":"https://lain.bgm.tv/a.jpg"}}]';
        return http.Response(
          r.method == 'POST' ? '{"total":1,"data":$items}' : '[{"weekday":{"id":1},"items":$items}]',
          200,
        );
      }),
    );
    final probe = await client.testConnectivity();
    expect(probe.details[3], contains('仅允许访问自定义源'));
    expect((await client.fetchEpisodeCatalog(12)).httpStatus, 503);
    expect(await client.fetchEpisodeStills(12), isEmpty);
    expect((await client.fetchCalendar()).days.single.items.single.coverUrl, isNull);
    expect(log, hasLength(5));
    expect(log.every((uri) => uri.toString().startsWith('https://mirror.example.test:8443/path/')), isTrue);
  });
}
