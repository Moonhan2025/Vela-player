import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/stream_cover_cache.dart';
import 'package:vela_desktop/src/quality/network_settings.dart';

void main() {
  test('hostname routing is limited to local proxies and canonical public artwork', () {
    const path = '/pic/cover/l/aa/bb/123_sample.jpg';
    final url = Uri.https('lain.bgm.tv', path);
    for (final proxy in [null, '192.0.2.1', 'localhost.example', '10.0.0.1']) {
      expect(StreamCoverCache.usesArtworkHostname(url, proxy), isFalse);
    }
    for (final proxy in ['127.0.0.1', '::1']) {
      for (final good in [url, Uri.https('lain.bgm.tv', '/pic/crt/m/ab/cd/12.jpg'),
        Uri.https('lain.bgm.tv', '/r/400/pic/crt/l/ab/cd/12_crt_q.jpg', {'r': '1690086632'}),
        Uri.https('image.tmdb.org', '/t/p/w500/xyz.jpg')]) {
        expect(StreamCoverCache.usesArtworkHostname(good, proxy), isTrue);
      }
      for (final other in [url.replace(host: 'lain.bgm.tv.example'), url.replace(port: 444),
        url.replace(scheme: 'http'), url.replace(userInfo: 'test'), url.replace(path: '/other'),
        url.replace(query: 'r=123&key=value'), url.replace(query: 'r=word'),
        url.replace(query: 'key=value'), url.replace(fragment: 'data')]) {
        expect(StreamCoverCache.usesArtworkHostname(other, proxy), isFalse);
      }
    }
  });


  group('subject credits', () {
    late VelaNetworkSettingsStore settings;
    setUp(() {
      final original = VelaNetworkSettingsStore.instance;
      addTearDown(() => VelaNetworkSettingsStore.instance = original);
      settings = VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(persistToDisk: false);
    });

    test('explicit requests preserve cast, distinct IDs and ordered staff roles', () async {
      final log = <Uri>[];
      final client = HttpBangumiSearchClient(client: MockClient((request) async {
        log.add(request.url);
        expect(request.method, 'GET');
        expect(request.followRedirects, isFalse);
        if (request.url.path.endsWith('/characters')) {
          return http.Response('''[
            {"id":1,"name":" A ","relation":"lead","images":{"medium":"http://lain.bgm.tv/a.jpg"},
             "actors":[{"name":"Voice"},{"name":"Voice"},{"name":"B","name_cn":"Local"},null]},
            {"id":2,"name":"C","images":{"grid":"https://external.test/img.jpg"}}
          ]''', 200);
        }
        return http.Response('''[
          {"id":3,"name":"X","relation":"direction"},
          {"id":4,"name":"X","relation":"producer"},
          {"id":3,"name":"X","relation":"writing"},
          {"id":3,"name":"X","relation":"direction"}
        ]''', 200);
      }));
      addTearDown(client.close);
      expect(await client.fetchSubjectCredits(0, characters: true), isNull);
      expect(log, isEmpty);
      final cast = await client.fetchSubjectCredits(12, characters: true);
      expect(log.single.toString(), 'https://api.bgm.tv/v0/subjects/12/characters');
      expect(cast, [
        (name: 'A', role: 'lead', imageUrl: 'https://lain.bgm.tv/a.jpg', actor: 'Voice / Local'),
        (name: 'C', role: '', imageUrl: null, actor: null),
      ]);
      final staff = await client.fetchSubjectCredits(12, characters: false);
      expect(log, hasLength(2));
      expect(log.last.path, '/v0/subjects/12/persons');
      expect(staff, [
        (name: 'X', role: 'direction / writing', imageUrl: null, actor: null),
        (name: 'X', role: 'producer', imageUrl: null, actor: null),
      ]);
    });

    test('empty, malformed, redirect and custom origin images remain distinct', () async {
      await settings.setBangumiBaseUrl('https://mirror.test/path');
      final responses = [
        http.Response('[]', 200),
        http.Response('[{"error":"missing"}]', 200),
        http.Response('{}', 200),
        http.Response('[]', 302, headers: {'location': 'https://elsewhere.test/'}),
        http.Response('[]', 503),
        http.Response('[{"id":2,"name":"A","images":{"grid":"https://lain.bgm.tv/c.jpg"}}]', 200),
      ];
      final client = HttpBangumiSearchClient(client: MockClient((r) async {
        expect(r.url.toString(), 'https://mirror.test/path/v0/subjects/9/persons');
        expect(r.followRedirects, isFalse);
        return responses.removeAt(0);
      }));
      addTearDown(client.close);
      expect(await client.fetchSubjectCredits(9, characters: false), isEmpty);
      for (var i = 0; i < 4; i++) {
        expect(await client.fetchSubjectCredits(9, characters: false), isNull);
      }
      final staff = await client.fetchSubjectCredits(9, characters: false);
      expect(staff!.single.imageUrl, isNull);
      expect(responses, isEmpty);
    });

    testWidgets('abort, timeout and source change discard late responses', (tester) async {
      for (final action in ['abort', 'timeout', 'switch']) {
        final gate = Completer<http.Response>();
        final stop = Completer<void>();
        var calls = 0;
        final client = HttpBangumiSearchClient(
          timeout: const Duration(seconds: 1),
          client: MockClient((r) {
            calls++;
            return gate.future;
          }),
        );
        addTearDown(client.close);
        final pending = client.fetchSubjectCredits(9, characters: true, abortTrigger: stop.future);
        await tester.pump();
        expect(calls, 1);
        final late = http.Response('[{"id":1,"name":"Old"}]', 200);
        switch (action) {
          case 'abort':
            stop.complete();
          case 'timeout':
            await tester.pump(const Duration(seconds: 1));
          case 'switch':
            await settings.setBangumiBaseUrl('https://other.test/api');
            gate.complete(late);
        }
        await tester.pump();
        expect(await pending, isNull, reason: action);
        if (!gate.isCompleted) gate.complete(late);
        await tester.pump();
        expect(calls, 1);
      }
    });
  });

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
