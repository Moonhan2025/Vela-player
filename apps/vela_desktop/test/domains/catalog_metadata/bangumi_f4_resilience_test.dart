import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/bangumi/proxy_transport.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/stream_cover_cache.dart';
import 'package:vela_desktop/src/quality/network_acceleration_policy.dart';
import 'package:vela_desktop/src/quality/network_settings.dart';

http.Response _json(Object body, {int status = 200}) => http.Response.bytes(
  utf8.encode(jsonEncode(body)),
  status,
  headers: const {'content-type': 'application/json'},
);

void main() {
  group('F4a next.bgm.tv/p1 primary & health memory', () {
    test('official default uses next → v0 → legacy → mirror fallback order', () async {
      final old = VelaNetworkSettingsStore.instance;
      addTearDown(() => VelaNetworkSettingsStore.instance = old);
      VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
        initial: const VelaNetworkSettings(
          bangumiAutoFallback: true,
          bangumiFallbackBaseUrl: 'https://backup.example.invalid',
        ),
        persistToDisk: false,
      );
      final hits = <Uri>[];
      final client = HttpBangumiSearchClient(
        client: MockClient((r) async {
          hits.add(r.url);
          if (r.url.host == 'backup.example.invalid') {
            return _json({
              'total': 1,
              'data': [
                {'id': 7, 'subject_id': 12, 'type': 0, 'sort': 1, 'name': 'MirrorEp'},
              ],
            });
          }
          return http.Response('', 503);
        }),
      );
      final result = await client.fetchEpisodeCatalog(12);
      expect(result.isComplete, isTrue);
      expect(result.episodes.single.title, 'MirrorEp');
      expect(hits.map((u) => '${u.host}${u.path}'), [
        'next.bgm.tv/p1/subjects/12/episodes',
        'api.bgm.tv/v0/episodes',
        'api.bgm.tv/subject/12/ep',
        'backup.example.invalid/v0/episodes',
      ]);
    });

    test('short-term health memory skips failed next during cooldown then recovers', () async {
      var now = DateTime.utc(2026, 1, 1, 0, 0, 0);
      final hits = <String>[];
      var failNext = true;
      final client = HttpBangumiSearchClient(
        clock: () => now,
        client: MockClient((r) async {
          hits.add(r.url.host);
          if (r.url.host == 'next.bgm.tv') {
            if (failNext) return http.Response('', 503);
            return _json({
              'total': 1,
              'data': [
                {'id': 2, 'subjectID': 12, 'type': 0, 'sort': 1, 'name': 'NextEp', 'nameCN': ''},
              ],
            });
          }
          return _json({
            'total': 1,
            'data': [
              {'id': 1, 'subject_id': 12, 'type': 0, 'sort': 1, 'name': 'V0Ep'},
            ],
          });
        }),
      );

      // 1st call: next fails with 503 -> falls back to v0, marks next unhealthy.
      expect((await client.fetchEpisodeCatalog(12)).episodes.single.title, 'V0Ep');
      expect(hits, ['next.bgm.tv', 'api.bgm.tv']);

      // 2nd call during cooldown (30s later): skips next, goes straight to v0.
      hits.clear();
      now = now.add(const Duration(seconds: 30));
      expect((await client.fetchEpisodeCatalog(12)).episodes.single.title, 'V0Ep');
      expect(hits, ['api.bgm.tv']);

      // 3rd call after cooldown (61s total): recovers and tries next first.
      hits.clear();
      failNext = false;
      now = now.add(const Duration(seconds: 31));
      expect((await client.fetchEpisodeCatalog(12)).episodes.single.title, 'NextEp');
      expect(hits, ['next.bgm.tv']);
    });

    test('custom bangumiBaseUrl never contacts next.bgm.tv', () async {
      final old = VelaNetworkSettingsStore.instance;
      addTearDown(() => VelaNetworkSettingsStore.instance = old);
      VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
        initial: const VelaNetworkSettings(
          bangumiBaseUrl: 'https://custom.example.invalid/api',
        ),
        persistToDisk: false,
      );
      final hosts = <String>[];
      final client = HttpBangumiSearchClient(
        client: MockClient((r) async {
          hosts.add(r.url.host);
          return http.Response('', 503);
        }),
      );
      final catalog = await client.fetchEpisodeCatalog(12);
      expect(catalog.httpStatus, 503);
      expect(hosts, ['custom.example.invalid']);
      expect(hosts, isNot(contains('next.bgm.tv')));
    });

    test('HTTP 200 JSON 404 masquerade on /p1 falls through to v0', () async {
      final hits = <Uri>[];
      final client = HttpBangumiSearchClient(
        client: MockClient((r) async {
          hits.add(r.url);
          if (r.url.host == 'next.bgm.tv') {
            return _json({'code': 404, 'error': 'Not Found'});
          }
          return _json({
            'total': 1,
            'data': [
              {'id': 5, 'subject_id': 12, 'type': 0, 'sort': 1, 'name': 'RecoveredV0'},
            ],
          });
        }),
      );
      final catalog = await client.fetchEpisodeCatalog(12);
      expect(catalog.isComplete, isTrue);
      expect(catalog.episodes.single.title, 'RecoveredV0');
      expect(hits.map((u) => u.host), ['next.bgm.tv', 'api.bgm.tv']);
    });
  });

  group('F4b cover rewrite & custom API + image mirror isolation', () {
    test('custom API + bangumiImageMirrorBaseUrl rewrites https and http lain covers', () {
      const settings = VelaNetworkSettings(
        bangumiBaseUrl: 'https://custom.example.invalid/api',
        bangumiImageMirrorBaseUrl: 'https://img.example.invalid/covers',
      );
      const policy = NetworkAccelerationPolicy(settings);
      expect(settings.effectiveBangumiImageBaseUrl, 'https://img.example.invalid/covers');
      expect(
        policy.cover('https://lain.bgm.tv/pic/cover/l/00/11/12.jpg'),
        'https://img.example.invalid/covers/pic/cover/l/00/11/12.jpg',
      );
      expect(
        policy.cover('http://lain.bgm.tv/pic/cover/l/00/11/12.jpg'),
        'https://img.example.invalid/covers/pic/cover/l/00/11/12.jpg',
      );
      expect(
        settings.allowsBangumiUri(Uri.parse('https://img.example.invalid/covers/pic/cover/l/00/11/12.jpg')),
        isTrue,
      );
      expect(settings.allowsBangumiUri(Uri.parse('https://lain.bgm.tv/pic/cover/l/00/11/12.jpg')), isFalse);
      expect(settings.allowsBangumiUri(Uri.parse('https://img.example.invalid/other/a.jpg')), isFalse);
      expect(policy.cover('https://lain.bgm.tv/pic/%2e%2e/secret.jpg'), isNull);
      expect(policy.cover('https://lain.bgm.tv/pic/../secret.jpg'), isNull);
      expect(policy.cover('https://user@lain.bgm.tv/pic/a.jpg'), isNull);
      expect(policy.cover('https://evil.example.invalid/a.jpg'), isNull);
    });

    test('custom API + bangumiImageFollowApi derives lain.<apiHost>[:port]', () {
      const settings = VelaNetworkSettings(
        bangumiBaseUrl: 'https://mirror.example.invalid:8443/api',
        bangumiImageFollowApi: true,
      );
      expect(settings.effectiveBangumiImageBaseUrl, 'https://lain.mirror.example.invalid:8443');
      expect(
        const NetworkAccelerationPolicy(settings).cover('https://lain.bgm.tv/pic/a.jpg'),
        'https://lain.mirror.example.invalid:8443/pic/a.jpg',
      );
      expect(
        settings.allowsBangumiUri(Uri.parse('https://lain.mirror.example.invalid:8443/pic/a.jpg')),
        isTrue,
      );
    });

    test('custom API without image mirror blocks lain.bgm.tv and StreamCoverCache never crashes', () async {
      final old = VelaNetworkSettingsStore.instance;
      final dir = await Directory.systemTemp.createTemp('vela_f4_cover_');
      addTearDown(() {
        VelaNetworkSettingsStore.instance = old;
        dir.deleteSync(recursive: true);
      });
      VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
        initial: const VelaNetworkSettings(
          bangumiBaseUrl: 'https://custom.example.invalid/api',
        ),
        persistToDisk: false,
      );
      const policy = NetworkAccelerationPolicy(
        VelaNetworkSettings(bangumiBaseUrl: 'https://custom.example.invalid/api'),
      );
      expect(policy.cover('https://lain.bgm.tv/pic/a.jpg'), isNull);
      expect(VelaNetworkSettingsStore.instance.allowedCover('https://lain.bgm.tv/pic/a.jpg'), isNull);

      final calls = <Uri>[];
      final cache = StreamCoverCache(
        resolveHostForTesting: (_) async => [InternetAddress('8.8.8.8')],
        dataDir: VelaDataDir.resolve({'LOCALAPPDATA': dir.path}),
        clientFactory: () async => MockClient((r) async {
          calls.add(r.url);
          return http.Response.bytes([1], 200, headers: const {'content-type': 'image/png'});
        }),
      );
      addTearDown(cache.close);
      expect(await cache.resolve('https://lain.bgm.tv/pic/a.jpg'), isNull);
      expect(calls, isEmpty);
    });

    test('StreamCoverCache rejects HTTP 200 non-image Content-Type and records diagnostic', () async {
      final dir = await Directory.systemTemp.createTemp('vela_f4_nonimg_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final cache = StreamCoverCache(
        resolveHostForTesting: (_) async => [InternetAddress('8.8.8.8')],
        dataDir: VelaDataDir.resolve({'LOCALAPPDATA': dir.path}),
        clientFactory: () async => MockClient(
          (_) async => _json({'code': 404, 'error': 'Not Found'}),
        ),
      );
      addTearDown(cache.close);
      expect(await cache.resolve('https://lain.bgm.tv/pic/missing.jpg'), isNull);
      expect(StreamCoverCache.coverDiagnostics, contains('status=200'));
      expect(StreamCoverCache.coverDiagnostics, contains('reason=non-image'));
    });

    test('custom API + image mirror fetches rewritten cover through StreamCoverCache and keeps cache key', () async {
      final old = VelaNetworkSettingsStore.instance;
      final dir = await Directory.systemTemp.createTemp('vela_f4_mirror_');
      addTearDown(() {
        VelaNetworkSettingsStore.instance = old;
        dir.deleteSync(recursive: true);
      });
      VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
        initial: const VelaNetworkSettings(
          bangumiBaseUrl: 'https://custom.example.invalid/api',
          bangumiImageMirrorBaseUrl: 'https://img.example.invalid/covers',
        ),
        persistToDisk: false,
      );
      final calls = <Uri>[];
      final cache = StreamCoverCache(
        resolveHostForTesting: (_) async => [InternetAddress('8.8.8.8')],
        dataDir: VelaDataDir.resolve({'LOCALAPPDATA': dir.path}),
        clientFactory: () async => MockClient((r) async {
          calls.add(r.url);
          return http.Response.bytes([1, 2, 3], 200, headers: const {'content-type': 'image/jpeg'});
        }),
      );
      addTearDown(cache.close);
      const original = 'https://lain.bgm.tv/pic/cover/l/00/11/12.jpg';
      expect(await cache.resolve(original), isNotNull);
      expect(cache.peek(original), isNotNull);
      expect(calls.single.toString(), 'https://img.example.invalid/covers/pic/cover/l/00/11/12.jpg');
    });
  });

  group('F4c connectivity test overhaul', () {
    test('caps concurrency to <= 2 and reports both next and v0 under official default', () async {
      var active = 0;
      var peak = 0;
      final client = HttpBangumiSearchClient(
        client: MockClient((r) async {
          active++;
          if (active > peak) peak = active;
          await Future<void>.delayed(const Duration(milliseconds: 25));
          try {
            if (r.url.path == '/p1/subjects/12/episodes') {
              return _json({
                'total': 1,
                'data': [
                  {'id': 1, 'subjectID': 12, 'type': 0, 'sort': 1, 'name': 'Ep', 'nameCN': ''},
                ],
              });
            }
            if (r.url.path == '/v0/episodes') {
              return http.Response('', 503);
            }
            if (r.method == 'POST') {
              return _json({
                'total': 1,
                'data': [
                  {
                    'id': 12,
                    'name': 'Show',
                    'images': {'large': 'https://lain.bgm.tv/a.jpg'},
                  },
                ],
              });
            }
            if (r.url.host == 'lain.bgm.tv') {
              return http.Response.bytes([1], 200, headers: const {'content-type': 'image/PNG'});
            }
            return _json([
              {
                'weekday': {'id': 1},
                'items': [
                  {'id': 12, 'name': 'Show'},
                ],
              },
            ]);
          } finally {
            active--;
          }
        }),
      );
      final report = await client.testConnectivity();
      expect(peak, lessThanOrEqualTo(2));
      expect(report.ok, isFalse);
      expect(report.details[2], contains('分集接口 ✗ HTTP 503'));
      expect(report.details[4], contains('分集接口(next) ✓ 200'));
      expect(report.details[3], contains('封面 ✓ 200'));
    });

    test('custom API + image mirror probes rewritten cover and never probes next.bgm.tv', () async {
      final old = VelaNetworkSettingsStore.instance;
      addTearDown(() => VelaNetworkSettingsStore.instance = old);
      VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
        initial: const VelaNetworkSettings(
          bangumiBaseUrl: 'https://custom.example.invalid/api',
          bangumiImageMirrorBaseUrl: 'https://img.example.invalid/covers',
        ),
        persistToDisk: false,
      );
      final urls = <Uri>[];
      final client = HttpBangumiSearchClient(
        client: MockClient((r) async {
          urls.add(r.url);
          if (r.url.path.endsWith('/episodes')) {
            return _json({
              'total': 1,
              'data': [
                {'id': 1, 'subject_id': 12, 'type': 0, 'sort': 1, 'name': 'Ep'},
              ],
            });
          }
          if (r.url.host == 'img.example.invalid') {
            return _json({'code': 404, 'error': 'Not Found'});
          }
          const items = [
            {
              'id': 12,
              'name': 'Show',
              'images': {'large': 'https://lain.bgm.tv/pic/a.jpg'},
            },
          ];
          return _json(
            r.method == 'POST'
                ? {'total': 1, 'data': items}
                : [
                    {
                      'weekday': {'id': 1},
                      'items': items,
                    },
                  ],
          );
        }),
      );
      final report = await client.testConnectivity();
      expect(urls.any((u) => u.host == 'next.bgm.tv'), isFalse);
      expect(urls.any((u) => u.host == 'lain.bgm.tv'), isFalse);
      expect(urls.any((u) => u.toString() == 'https://img.example.invalid/covers/pic/a.jpg'), isTrue);
      expect(report.ok, isFalse);
      expect(report.details[3], contains('非图片响应'));
    });

    test('API probe rejects HTTP 200 JSON 404 masquerade', () async {
      final client = HttpBangumiSearchClient(
        client: MockClient((_) async => _json({'code': 404, 'error': 'Not Found'})),
      );
      final report = await client.testConnectivity();
      expect(report.ok, isFalse);
      expect(report.statusCode, 404);
      expect(report.details[0], contains('HTTP 404'));
      expect(report.details[4], contains('HTTP 404'));
    });

    test('classifies TLS/SNI vs DNS vs TCP failures accurately', () {
      expect(
        classifyBangumiProbeError(const HandshakeException('Connection terminated during handshake')),
        'TLS/SNI 握手失败或被阻断',
      );
      expect(
        classifyBangumiProbeError(const SocketException('Connection reset during TLS handshake')),
        'TLS/SNI 握手失败或被阻断',
      );
      expect(
        classifyBangumiProbeError(http.ClientException('TLS handshake failed')),
        'TLS/SNI 握手失败或被阻断',
      );
      expect(
        classifyBangumiProbeError(const SocketException('Failed host lookup: example.invalid')),
        'DNS 解析失败',
      );
      expect(
        classifyBangumiProbeError(const SocketException('Connection refused')),
        'TCP 连接失败',
      );
    });
  });
}
