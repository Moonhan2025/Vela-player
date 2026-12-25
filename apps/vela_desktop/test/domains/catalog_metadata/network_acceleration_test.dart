import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/stream_cover_cache.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/bangumi_data_fallback_client.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_repository_index.dart';
import 'package:vela_desktop/src/quality/network_acceleration_policy.dart';
import 'package:vela_desktop/src/quality/network_settings.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/control_center/network_settings_pane.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_view.dart';

const settings = VelaNetworkSettings(
  bangumiAutoFallback: true,
  bangumiFallbackBaseUrl: 'https://example.invalid',
  bangumiImageMirrorBaseUrl: 'https://example.invalid/covers',
  ruleRepositoryAcceleratorPrefix: 'https://example.invalid/r',
);

class _Fetcher implements StreamRepositoryFetcher {
  final calls = <Uri>[];
  @override
  Future<StreamRepositoryFetchResponse> fetch(
    Uri uri, {
    required int maxBytes,
    StreamRequestCancellation? cancellation,
  }) async {
    calls.add(uri);
    if (calls.length == 1) {
      return StreamRepositoryFetchResponse.failure('timeout', '');
    }
    return StreamRepositoryFetchResponse.success(
      statusCode: 200,
      headers: {'content-type': 'application/json'},
      uri: uri,
      bodyBytes: utf8.encode(
        '[{"name":"fixture","version":"1","useNativePlayer":true,"antiCrawlerEnabled":false,"author":"test","lastUpdate":"2026-01-01"}]',
      ),
    );
  }
}

Widget wrap(Widget child) => MaterialApp(
  home: VelaAppearanceScope(
    tokens: VelaVisualTokens.fromPreferences(AppearancePreferences.defaults),
    child: Scaffold(body: child),
  ),
);

void main() {
  group('live network routes', () {
    late VelaNetworkSettingsStore store;
    setUp(() {
      final old = VelaNetworkSettingsStore.instance;
      addTearDown(() => VelaNetworkSettingsStore.instance = old);
      VelaNetworkSettingsStore.instance = store = VelaNetworkSettingsStore(
        initial: settings.copyWith(
          bangumiFallbackBaseUrl: 'https://mirror.invalid/api',
        ),
        persistToDisk: false,
      );
    });
    test(
      'probe validates seasonal POST even after calendar succeeds',
      () async {
        final calls = <String>[];
        final client = HttpBangumiSearchClient(
          client: MockClient((r) async {
            calls.add('${r.method} ${r.url.path}');
            if (r.method == 'POST') {
              return http.Response('{"data":[],"total":0}', 200);
            }
            if (r.url.path == '/v0/episodes') {
              return http.Response('{"total":1,"data":[{"id":1,"subject_id":12,"type":0,"sort":1,"name":"Show"}]}', 200);
            }
            if (r.url.host == 'lain.bgm.tv') {
              return http.Response.bytes(
                [1],
                200,
                headers: {'content-type': 'image/png'},
              );
            }
            return http.Response(
              '[{"weekday":{"id":1},"items":[{"id":1,"name":"test","images":{"large":"https://lain.bgm.tv/a.jpg"}}]}]',
              200,
            );
          }),
        );
        final result = await client.testConnectivity();
        expect(
          calls,
          unorderedEquals([
            'GET /calendar',
            'GET /v0/episodes',
            'GET /p1/subjects/12/episodes',
            'POST /v0/search/subjects',
            'GET /covers/a.jpg',
          ]),
        );
        expect(result.ok, isFalse);
        expect(result.errorMessage, contains('当季新番'));
        expect(result.details.last, contains('离线放送表'));
      },
    );

    test('pending schedules never cross network revisions; invalid and empty pages fall back', () async {
      final root = await Directory.systemTemp.createTemp();
      addTearDown(() => root.delete(recursive: true));
      final started = Completer<void>(), release = Completer<void>();
      var calls = 0;
      final now = DateTime(2026, 10, 5);
      final file = File('${root.path}/schedule.json');
      final fallback = BangumiDataFallbackClient(
        cache: file,
        download: () async {
          final n = ++calls;
          if (n == 1) {
            started.complete();
            await release.future;
          }
          return utf8.encode(
            '{"items":[{"type":"web","begin":"2026-10-01","title":"show$n"}]}',
          );
        },
      );
      final old = fallback.load(now: now);
      await started.future;
      await store.update(store.value.copyWith(proxyMode: VelaProxyMode.system));
      expect((await fallback.load(now: now)).single.subject.name, 'show2');
      release.complete();
      expect(await old, isEmpty);
      await file.setLastModified(now);
      final discovery = BangumiDiscoveryStore(
        client: HttpBangumiSearchClient(
          client: MockClient(
            (r) async => http.Response(
              r.method == 'POST' ? '{"data":[],"total":0}' : '{}',
              200,
            ),
          ),
        ),
      );
      for (final section in [
        StreamDiscoverySection.calendar,
        StreamDiscoverySection.currentSeason,
      ]) {
        final loader = section == StreamDiscoverySection.calendar
            ? discovery.calendarLoader(now: now, fallback: fallback)
            : discovery.currentSeasonLoader(now: now, fallback: fallback);
        final page = await loader(
          StreamDiscoveryPageRequest(
            section: section,
            page: 0,
            pageSize: 20,
            query: '',
            refresh: true,
            abortTrigger: Completer<void>().future,
          ),
        );
        expect(page.offline, isTrue);
        expect(
          (page.items.isEmpty ? page.calendarDays.single.items : page.items)
              .single
              .name,
          'show2',
        );
      }
      expect(calls, 2);
    });
    test('expired local schedule displays before the online update', () async {
      final root = await Directory.systemTemp.createTemp();
      addTearDown(() => root.delete(recursive: true));
      final file = File('${root.path}/schedule.json');
      await file.writeAsString(
        '{"items":[{"type":"web","begin":"2026-10-04","title":"Local"}]}',
      );
      await file.setLastModified(DateTime(2026, 10, 5));
      final release = Completer<void>();
      final fallback = BangumiDataFallbackClient(
        cache: file,
        download: () async {
          await release.future;
          throw TimeoutException('unavailable');
        },
      );
      final rows = await fallback.load(now: DateTime(2026, 10, 8))
          .timeout(const Duration(seconds: 2));
      expect(rows.single.subject.name, 'Local');
      expect(fallback.usingStale, isTrue);
      release.complete();
      await Future<void>.delayed(Duration.zero);
      expect(fallback.diagnostic, '下载超时');
    });

    test('429 and its cooldown never download the schedule', () async {
      var downloads = 0;
      final fallback = BangumiDataFallbackClient(download: () async {
        downloads++;
        return utf8.encode('{}');
      });
      final discovery = BangumiDiscoveryStore(
        client: HttpBangumiSearchClient(
          client: MockClient((r) async => http.Response('', 429)),
        ),
      );
      for (var i = 0; i < 2; i++) {
        final page = await discovery.currentSeasonLoader(fallback: fallback)(
          StreamDiscoveryPageRequest(
            section: StreamDiscoverySection.currentSeason,
            page: 0,
            pageSize: 20,
            query: '',
            refresh: true,
            abortTrigger: Completer<void>().future,
          ),
        );
        expect(page.offline, isFalse);
        expect(page.status, StreamDiscoveryPageStatus.failed);
      }
      expect(downloads, 0);
    });

    test('calendar retries only once and probes stay independent', () async {
      final hosts = <String>[];
      final client = HttpBangumiSearchClient(
        client: MockClient((r) async {
          hosts.add(r.url.host);
          if (hosts.length > 2) {
            throw const SocketException('sensitive proxy details');
          }
          return http.Response('', hosts.length == 1 ? 503 : 502);
        }),
      );
      expect((await client.fetchCalendar()).httpStatus, 503);
      expect(hosts, ['api.bgm.tv', 'mirror.invalid']);
      final probe = await client.testConnectivity();
      expect(probe.ok, isFalse);
      expect(probe.errorMessage, isNot(contains('sensitive')));
      expect(
        hosts.skip(2),
        unorderedEquals(['api.bgm.tv', 'api.bgm.tv', 'api.bgm.tv', 'next.bgm.tv']),
      );
    });
    for (final mode in [
      'timeout',
      'socket',
      '503',
      '429',
      '404',
      'invalid',
      'cancel',
      'private',
      'disabled',
    ]) {
      test('search fallback $mode', () async {
        if (mode == 'private') {
          VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
            initial: settings.copyWith(
              bangumiFallbackBaseUrl: 'https://127.0.0.1',
            ),
            persistToDisk: false,
          );
        }
        if (mode == 'disabled') {
          await store.update(settings.copyWith(bangumiAutoFallback: false));
        }
        final calls = <http.Request>[];
        final client = HttpBangumiSearchClient(
          client: MockClient((r) async {
            calls.add(r);
            if (calls.length == 1) {
              switch (mode) {
                case 'timeout':
                  throw TimeoutException('timeout');
                case 'socket':
                  throw const SocketException('offline');
                case 'cancel':
                  throw http.RequestAbortedException(r.url);
                case 'invalid':
                  return http.Response('invalid', 200);
                default:
                  return http.Response('', int.tryParse(mode) ?? 503);
              }
            }
            return http.Response('{"data":[{"id":42,"name":"Example"}]}', 200);
          }),
        );
        final items = await client.searchAnime('Example', bypassCache: true);
        final retry = ['timeout', 'socket', '503'].contains(mode);
        expect(calls.length, retry ? 2 : 1);
        if (retry) {
          expect(items.single.id, 42);
          expect(
            calls.last.url.toString(),
            'https://mirror.invalid/api/v0/search/subjects?limit=10',
          );
          expect(calls.last.bodyBytes, calls.first.bodyBytes);
          expect(calls.last.followRedirects, isFalse);
          expect(
            calls.last.headers.containsKey('proxy-authorization'),
            isFalse,
          );
        }
      });
    }
    test(
      'cover downloads follow updates while cache keys retain original URLs',
      () async {
        final dir = await Directory.systemTemp.createTemp();
        addTearDown(() => dir.delete(recursive: true));
        final calls = <String>[];
        final cache = StreamCoverCache(
          resolveHostForTesting: (_) async => [InternetAddress('8.8.8.8')],
          dataDir: VelaDataDir.resolve({'LOCALAPPDATA': dir.path}),
          clientFactory: () async => MockClient((r) async {
            calls.add(r.url.toString());
            return http.Response(
              'bytes',
              200,
              headers: const {'content-type': 'image/jpeg'},
            );
          }),
        );
        addTearDown(cache.close);
        const first = 'https://lain.bgm.tv/a.jpg';
        expect(await cache.resolve(first), isNotNull);
        await store.update(VelaNetworkSettings.defaults);
        expect(await cache.resolve(first), isNotNull);
        await cache.resolve('https://lain.bgm.tv/b.jpg');
        expect(calls, [
          'https://example.invalid/covers/a.jpg',
          'https://lain.bgm.tv/b.jpg',
        ]);
      },
    );
  });

  test('legacy defaults, normalization and public routes', () {
    expect(
      VelaNetworkSettings.fromJson({}).effectiveBangumiBaseUrl,
      'https://api.bgm.tv',
    );
    expect(
      VelaNetworkSettings.fromJson({
        'bangumiBaseUrl': 'https://example.invalid/',
      }).effectiveBangumiBaseUrl,
      'https://example.invalid',
    );
    expect(VelaNetworkSettings.fromJson(settings.toJson()), settings);
    for (final url in [
      'http://example.invalid',
      'https://127.1',
      'https://[::1]',
      'https://192.168.0.1',
      'https://10.1.1.1',
      'https://a.local',
      'https://user@example.invalid',
    ]) {
      expect(
        VelaNetworkSettings.validateBangumiBaseUrl(url).isValid,
        false,
        reason: url,
      );
    }
    const policy = NetworkAccelerationPolicy(settings);
    expect(policy.backup, settings.bangumiFallbackBaseUrl);
    expect(
      NetworkAccelerationPolicy(
        settings.copyWith(bangumiBaseUrl: 'https://example.invalid'),
      ).backup,
      isNull,
    );
    expect(
      policy.cover('https://lain.bgm.tv/p?q=1'),
      'https://example.invalid/covers/p?q=1',
    );
    expect(
      NetworkAccelerationPolicy(settings.copyWith(bangumiImageFollowApi: true))
          .cover('https://lain.bgm.tv/p'),
      'https://lain.example.invalid/p',
    );
    expect(
      policy.cover('https://lain.bgm.tv.example.invalid/p'),
      'https://lain.bgm.tv.example.invalid/p',
    );
    expect(
      policy.repository(Uri.parse('https://github.com/a')).toString(),
      'https://example.invalid/r/https://github.com/a',
    );
  });
  test(
    'offline API retries once, success and cancellation never replay',
    () async {
      const policy = NetworkAccelerationPolicy(settings);
      final calls = <String>[];
      Future<String> attempt(bool offline) => policy.recover(
        primaryUrl: VelaNetworkSettings.defaultBangumiBaseUrl,
        primary: 'primary',
        unavailable: offline,
        retry: (root) async {
          calls.add(root);
          return 'backup';
        },
        failed: (result) => result.isEmpty,
      );
      expect(await attempt(false), 'primary');
      expect(await attempt(true), 'backup');
      expect(calls, [settings.bangumiFallbackBaseUrl]);
    },
  );
  test('GitHub accelerator failure retries original index', () async {
    final old = VelaNetworkSettingsStore.instance;
    addTearDown(() => VelaNetworkSettingsStore.instance = old);
    VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
      initial: settings,
      persistToDisk: false,
    );
    final fetcher = _Fetcher();
    const url = 'https://raw.githubusercontent.com/a/b/main/index.json';
    await StreamRepositoryClient(fetcher: fetcher).loadIndex(url);
    expect(fetcher.calls.map((uri) => uri.toString()), [
      'https://example.invalid/r/$url',
      url,
    ]);
  });
  testWidgets('timeout uses seasonal disk schedule and allows direct search', (
    tester,
  ) async {
    final result = await tester.runAsync(() async {
      final dir = await Directory.systemTemp.createTemp();
      try {
        final now = DateTime(2026, 10, 10);
        final file = File('${dir.path}/cache.json');
        var calls = 0;
        final fallback = BangumiDataFallbackClient(
          cache: file,
          download: () async {
            calls++;
            return utf8.encode(
              '{"items":[{"type":"tv","begin":"2026-10-05T12:00:00","title":"作品名","titleTranslate":{"zh-Hans":["中文名"]},"sites":[{"site":"bangumi","id":"123"}]},{"type":"tv","begin":"2026-07-01","title":"旧番"}]}',
            );
          },
        );
        final store = BangumiDiscoveryStore(
          client: HttpBangumiSearchClient(
            client: MockClient((_) async => throw TimeoutException('offline')),
          ),
        );
        final page =
            await store.currentSeasonLoader(now: now, fallback: fallback)(
              StreamDiscoveryPageRequest(
                section: StreamDiscoverySection.currentSeason,
                page: 0,
                pageSize: 20,
                query: '',
                refresh: true,
                abortTrigger: Completer<void>().future,
              ),
            );
        expect(page.items.single.id, 123);
        await file.setLastModified(now);
        expect((await fallback.load(now: now)).single.weekday, 1);
        final calendar =
            await store.calendarLoader(now: now, fallback: fallback)(
              StreamDiscoveryPageRequest(
                section: StreamDiscoverySection.calendar,
                page: 0,
                pageSize: 20,
                query: '',
                refresh: true,
                abortTrigger: Completer<void>().future,
              ),
            );
        expect(calendar.calendarDays.single.label, '星期一');
        expect(calendar.calendarDays.single.items.single.name, '作品名');
        expect(calls, 1);
        return page;
      } finally {
        await dir.delete(recursive: true);
      }
    });
    String? query;
    await tester.pumpWidget(
      wrap(
        StreamDiscoveryView(
          onOpenSubject: (_) {},
          onManageSources: () {},
          loadCurrentSeason: (_) async => result!,
          onFallbackSearch: (q) => query = q,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('离线放送表'), findsOneWidget);
    expect(find.text('中文名'), findsWidgets);
    await tester.tap(find.text('在线搜索').first);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('stream-discovery-search-field')),
      '作品名',
    );
    await tester.tap(find.text('直搜播放来源和本地番剧库'));
    await tester.pump();
    expect(query, '作品名');
  });
  testWidgets('settings save and probe both targets', (tester) async {
    final store = VelaNetworkSettingsStore(persistToDisk: false);
    final probes = <String>[];
    await tester.pumpWidget(
      wrap(
        NetworkSettingsPane(
          settingsStore: store,
          onTestConnectivity: (s) async {
            probes.add(s.effectiveBangumiBaseUrl);
            return const BangumiConnectivityResult(ok: true, elapsedMs: 42);
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    for (final finder in [
      find.text('官方优先 · 超时自动切换备用镜像'),
      find.byKey(const ValueKey('network-backup')),
      find.text('保存访问加速设置'),
      find.byKey(const ValueKey('network-test-connectivity')),
    ]) {
      await tester.ensureVisible(finder);
      await tester.pumpAndSettle();
      if (finder.evaluate().first.widget is TextField) {
        await tester.enterText(finder, 'https://example.invalid');
      } else {
        await tester.tap(finder);
      }
      await tester.pumpAndSettle();
    }
    expect(store.value.bangumiAutoFallback, true);
    expect(probes, ['https://api.bgm.tv', 'https://example.invalid']);
  });
}
