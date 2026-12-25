import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/bangumi_discovery_cache.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/recent_thumb_cache.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart' show StreamRuleRoute;
import 'package:vela_desktop/src/media/stream_cover_cache.dart';
import 'package:vela_desktop/src/quality/network_settings.dart';
import 'package:vela_desktop/src/quality/vela_http_client_factory.dart';
import 'package:vela_desktop/src/quality/windows_proxy_resolver.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/bangumi_rebind_dialog.dart';
import 'package:vela_desktop/src/ui/control_center/network_settings_pane.dart';
import 'package:vela_desktop/src/ui/workspace/stream_cover_image.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_binding.dart';
import 'package:vela_desktop/src/ui/workspace/workspace.dart';

import 'fixtures/episode_catalog.dart' show ep, page, root, temp;

const historyUrl = 'https://lain.bgm.tv/old.jpg';

class _SearchResults implements VelaPlayerController {
  @override
  Future<List<BangumiSubjectCandidate>> searchBangumiAnime(
    String keyword, {
    Future<void>? abortTrigger,
  }) async => const [
    BangumiSubjectCandidate(
      id: 12,
      name: 'Show',
      nameCn: '',
      coverUrl: historyUrl,
    ),
  ];

  @override
  Null manualBangumiBindingForRecent(RecentWatchEntry entry) => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _DispatchRecorder implements HttpClient {
  final hits = <Uri>[];

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    hits.add(url);
    throw const SocketException('recorded dispatch');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.isSetter || invocation.memberName == #close) return null;
    return super.noSuchMethod(invocation);
  }
}

class _DelayedResolver extends WindowsProxyResolver {
  final entered = Completer<void>();
  final release = Completer<ResolvedProxy>();
  @override
  Future<ResolvedProxy> resolveFromSettings([VelaNetworkSettings? settings]) {
    if (!entered.isCompleted) entered.complete();
    return release.future;
  }
}

Future<bool> _coldFeedExists(String path) => Isolate.run(() async {
  final disk = BangumiDiscoveryCache(directory: Directory(path));
  return await disk.readSubjectPage('popular:20:0') != null;
});

Future<void> _commitNewGeneration(String path, BangumiEpisodeCatalog catalog) => Isolate.run(() async {
  final a = BangumiDiscoveryCache(directory: Directory(path));
  if (!await a.clear()) throw StateError('clear failed');
  await a.writeEpisodes(catalog, 'policy', DateTime.now(), () => true);
  if ((await a.readEpisodes(12, 'policy'))?.value.episodes.length != 200) {
    throw StateError('missing G1');
  }
});

Future<int?> _coldCount(String path) => Isolate.run(() async {
  final c = BangumiDiscoveryCache(directory: Directory(path));
  return (await c.readEpisodes(12, 'policy'))?.value.episodes.length;
});

http.Response _feed(String key, int id) {
  final items = [
    {'id': id, 'name': 'Anime $id', 'type': 2},
  ];
  return http.Response(
    jsonEncode(
      key == 'calendar'
          ? [
              {
                'weekday': {'id': 1},
                'items': items,
              },
            ]
          : {'total': 1, 'data': items},
    ),
    200,
  );
}

Future<({int? id, BangumiFetchIssue? issue})> _refreshFeed(
  String key,
  BangumiDiscoveryStore store, {
  bool force = false,
}) async {
  if (key == 'calendar') {
    final result = await store.refreshCalendar(forceRefresh: force);
    return (id: result.value?.days.single.items.single.id, issue: result.issue);
  }
  final result = key == 'popular'
      ? await store.refreshPopular(forceRefresh: force)
      : await store.refreshCurrentSeason(forceRefresh: force, now: DateTime.utc(2026, 10));
  return (id: result.value?.items.single.id, issue: result.issue);
}

Future<void> _replaceFeed(String path, String key) => Isolate.run(() async {
  VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(persistToDisk: false);
  final cache = BangumiDiscoveryCache(directory: Directory(path));
  if (!await cache.clear()) throw StateError('clear failed');
  final store = BangumiDiscoveryStore(
    diskCache: cache,
    client: HttpBangumiSearchClient(client: MockClient((_) async => _feed(key, 202))),
  );
  if ((await _refreshFeed(key, store)).id != 202) {
    throw StateError('G1 refresh failed');
  }
});

void main() {
  group('cache revision and cover origin guards', () {
    late VelaNetworkSettingsStore settings;
    setUp(() {
      final old = VelaNetworkSettingsStore.instance;
      addTearDown(() => VelaNetworkSettingsStore.instance = old);
      settings = VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
        persistToDisk: false,
      );
    });
    test('RT-02 history and candidate images use controlled cache', () {
      for (final path in [
        'workspace/workspace_library_view',
        'bangumi_rebind_dialog',
      ]) {
        final body = File('lib/src/ui/$path.dart').readAsStringSync();
        expect(body, isNot(contains('Image.network(')));
        expect(body, contains('StreamCoverImage('));
      }
    });
    testWidgets(
      'RT-02 official history and rebind candidates cannot contact CDN after switch',
      (tester) async {
        final old = StreamCoverCache.instance;
        final hits = <Uri>[];
        final hosts = <String>[];
        final cache = StreamCoverCache.instance = StreamCoverCache(
          resolveHostForTesting: (host) async {
            hosts.add(host);
            return [];
          },
          clientFactory: () async => MockClient((r) async {
            hits.add(r.url);
            return http.Response('', 404);
          }),
        );
        addTearDown(() {
          cache.close();
          StreamCoverCache.instance = old;
        });
        await tester.binding.setSurfaceSize(const Size(1280, 800));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final item = WorkspaceSeriesCardModel(
          canonicalId: 'bangumi:12',
          title: 'Show',
          episodeCount: 1,
          remoteCoverUrl: historyUrl,
          action: const SeriesPlaybackAction.online(
            state: SeriesPlaybackState.watching,
          ),
        );
        await settings.setBangumiBaseUrl(root);
        Future<void> show(Widget child) async {
          await tester.pumpWidget(
            MaterialApp(
              home: VelaAppearanceScope(
                tokens: VelaVisualTokens.fromPreferences(
                  AppearancePreferences.defaults,
                ),
                child: Scaffold(body: child),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          expect(find.byType(StreamCoverImage), findsOneWidget);
          expect(
            find.byWidgetPredicate((w) => w is Image && w.image is NetworkImage),
            findsNothing,
          );
          expect(hits, isEmpty);
          expect(hosts, isEmpty);
        }

        await show(
          WorkspaceLibraryView(
            items: [item],
            hasNetworkSources: false,
            activeFilter: WorkspaceSourceFilter.all,
            onFilterChanged: (_) {},
            sort: WorkspaceLibrarySort.title,
            onSortChanged: (_) {},
            viewMode: WorkspaceLibraryViewMode.list,
            onViewModeChanged: (_) {},
            onPlaySeries: (_) {},
            onOpenDrawer: (_) {},
          ),
        );
        await show(
          BangumiRebindDialog(
            controller: _SearchResults(),
            entry: RecentWatchEntry(
              displayTitle: 'Show',
              locator: 'Show.mkv',
              episodeKey: 'ep1',
              lastPosition: Duration.zero,
              duration: Duration.zero,
              lastOpenedAt: DateTime.now(),
              bangumiCoverUrl: historyUrl,
            ),
          ),
        );
      },
    );
    test('RT-03 recent thumbnail stops even on an in-prefix redirect', () async {
      await settings.setBangumiBaseUrl(root);
      final hits = <Uri>[];
      final cache = RecentThumbCache(
        dataDir: VelaDataDir.resolve({'LOCALAPPDATA': temp().path}),
        coverClient: MockClient((r) async {
          hits.add(r.url);
          expect(r.followRedirects, isFalse);
          return http.Response('', 302, headers: {'location': '/bgm/loop'});
        }),
      );
      addTearDown(cache.close);
      const url = '$root/a.jpg';
      await cache.ensureRemoteCover(deriveThumbnailCacheKey(url), url);
      expect(hits, [Uri.parse(url)]);
    });
    test(
      'RT-04 only missing or valid empty settings select official by default',
      () async {
        final file = File('${temp().path}/config.json');
        for (final state in [
          NetworkLoadState.missingFirstRun,
          NetworkLoadState.valid,
        ]) {
          if (state == NetworkLoadState.valid) {
            file.writeAsStringSync('{"bangumiBaseUrl":""}');
          }
          final store = VelaNetworkSettingsStore(filePath: file.path);
          expect(store.loadState, NetworkLoadState.loading);
          await store.ensureLoaded();
          expect(store.loadState, state);
          expect(store.value.usesCustomBangumiBaseUrl, isFalse);
        }
      },
    );
    test('RT-03 enforce path segment and port', () async {
      for (final base in [root, 'https://api.bgm.tv/proxy']) {
        await settings.setBangumiBaseUrl(base);
        bool ok(String s) => settings.value.allowsBangumiUri(Uri.parse(s));
        expect(ok(base), isTrue);
        expect(ok('$base/cover.jpg'), isTrue);
        expect(ok('${base}2/cover.jpg'), isFalse);
        expect(ok('$base/../outside'), isFalse);
        expect(ok('$base/%2f..%2Foutside'), isFalse);
        expect(
          ok(
            base
                .replaceFirst('.tv/', '.tv:8443/')
                .replaceFirst('.org/', '.org:8443/'),
          ),
          isFalse,
        );
      }
    });
    for (final location in [
      '/bgm/again',
      '/outside',
      'https://lain.bgm.tv/a.jpg',
    ]) {
      test('RT-03 no second hop $location', () async {
        await settings.setBangumiBaseUrl(root);
        final hits = <Uri>[];
        final cache = StreamCoverCache(
          dataDir: VelaDataDir.resolve({'LOCALAPPDATA': temp().path}),
          resolveHostForTesting: (_) async => [InternetAddress('8.8.8.8')],
          clientFactory: () async => MockClient((r) async {
            hits.add(r.url);
            return http.Response('', 302, headers: {'location': location});
          }),
        );
        addTearDown(cache.close);
        await cache.resolve('https://lain.bgm.tv/history.jpg');
        await cache.resolve('$root/cover.jpg');
        expect(hits, [Uri.parse('$root/cover.jpg')]);
      });
    }
    for (final raw in [
      '{',
      '{"bangumiBaseUrl":null}',
      '{"bangumiBaseUrl":42}',
      '{"bangumiBaseUrl":null,"bangumiImageFollowApi":true}',
      '{"bangumiImageFollowApi":true}',
      '{"bangumiBaseUrl":"$root"}',
    ]) {
      test('RT-04 cold configuration $raw', () async {
        final file = File('${temp().path}/settings.json')..writeAsStringSync(raw);
        final cold = VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
          filePath: file.path,
        );
        final hits = <Uri>[];
        final result = await HttpBangumiSearchClient(
          client: MockClient((r) async {
            hits.add(r.url);
            return page(1);
          }),
        ).fetchEpisodeCatalog(12);
        await cold.load();
        expect(
          hits.map((u) => u.host),
          raw.contains(root) ? ['mirror.example.org'] : isEmpty,
        );
        if (!raw.contains(root)) expect(result.issue?.name, 'configuration');
      });
    }
    test('RT-08 old proxy socket failure cannot replay directly', () async {
      final sent = Completer<void>();
      final release = Completer<void>();
      var direct = 0;
      final transport = ProxyAwareHttpClientProvider.withDeadProxyFallback(
        MockClient((_) async {
          sent.complete();
          await release.future;
          throw const SocketException('proxy down');
        }),
        () => MockClient((_) async {
          direct++;
          return page(12);
        }),
      );
      addTearDown(transport.close);
      final pending = transport.get(Uri.parse('https://api.bgm.tv/calendar'));
      await sent.future;
      await settings.setBangumiBaseUrl(root);
      release.complete();
      await expectLater(pending, throwsA(isA<http.RequestAbortedException>()));
      expect(direct, 0);
    });
    test('RT-08 probe binds cancellation on change', () async {
      final sent = Completer<void>();
      final gate = Completer<http.StreamedResponse>();
      var cancelled = 0;
      final client = HttpBangumiSearchClient(
        client: MockClient.streaming((r, body) async {
          if (r is http.AbortableRequest) {
            r.abortTrigger?.then((_) {
              cancelled++;
            });
          }
          if (!sent.isCompleted) sent.complete();
          return gate.future;
        }),
      );
      final pending = client.testConnectivity();
      await sent.future;
      await settings.setBangumiBaseUrl(root);
      await Future<void>.delayed(Duration.zero);
      gate.complete(http.StreamedResponse(const Stream.empty(), 503));
      await pending;
      expect(cancelled, greaterThan(0));
    });
    for (final code in [403, 429]) {
      testWidgets('RT-09 keep V0 after Next $code', (tester) async {
        final hits = <Uri>[];
        final c = HttpBangumiSearchClient(
          client: MockClient((r) async {
            hits.add(r.url);
            if (r.url.host == 'next.bgm.tv') {
              await Future<void>.delayed(const Duration(milliseconds: 100));
              return http.Response('', code);
            }
            await Future<void>.delayed(const Duration(milliseconds: 4700));
            return page(12);
          }),
        );
        final pending = c.fetchEpisodeCatalog(12);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 4500));
        await tester.pump(const Duration(milliseconds: 200));
        expect((await pending).isComplete, isTrue);
        expect(hits, hasLength(2));
      });
    }
    for (final evidence in ['both', 'cache', 'V0', 'Next-invalid-row']) {
      test('RT-10 200 known from $evidence, Legacy truncated at 100', () async {
        var fail = false;
        final store = BangumiDiscoveryStore(
          client: HttpBangumiSearchClient(
            client: MockClient((r) async {
              final offset =
                  int.tryParse(r.url.queryParameters['offset'] ?? '') ?? 0;
              final rows = List.generate(100, (i) => ep(i + offset + 1));
              if (r.url.path.endsWith('/ep')) {
                return http.Response(jsonEncode({'id': 12, 'eps': rows}), 200);
              }
              if (fail &&
                  evidence == 'Next-invalid-row' &&
                  r.url.host == 'next.bgm.tv') {
                return http.Response(
                  jsonEncode({
                    'total': 200,
                    'data': [null],
                  }),
                  200,
                );
              }
              if (fail &&
                  (evidence == 'Next-invalid-row' ||
                      evidence == 'cache' ||
                      offset > 0 ||
                      r.url.host == 'next.bgm.tv')) {
                return http.Response('', 503);
              }
              return http.Response(jsonEncode({'total': 200, 'data': rows}), 200);
            }),
          ),
        );
        if (evidence == 'both' || evidence == 'cache') {
          expect((await store.refreshEpisodeCatalog(12)).isComplete, isTrue);
        }
        fail = true;
        final r = await store.refreshEpisodeCatalog(12);
        expect(r.status, BangumiFetchStatus.partial);
        if (evidence == 'both' || evidence == 'cache') {
          expect(r.value!.episodes, hasLength(200));
        } else {
          expect(store.readEpisodeCatalog(12), isNull);
        }
      });
    }
    test('RT-11 clear shields residual files', () async {
      final dir = temp();
      final disk = BangumiDiscoveryCache(directory: dir);
      final store = BangumiDiscoveryStore(
        diskCache: disk,
        client: HttpBangumiSearchClient(client: MockClient((_) async => page(1))),
      );
      await store.refreshEpisodeCatalog(12);
      final f = dir.listSync().whereType<File>().single;
      final old = f.readAsBytesSync();
      final clear = disk.clear();
      final read = store.readCachedEpisodeCatalog(12);
      await clear;
      expect(await read, isNull);
      f.writeAsBytesSync(old);
      expect(await store.readCachedEpisodeCatalog(12), isNull);
    });
    for (final change in ['switch', 'clear']) {
      test('RT-11 $change during detail rejects old projection', () async {
        final gate = Completer<BangumiDiscoveryRefresh<BangumiEpisodeCatalog>>();
        final store = BangumiDiscoveryStore(
          client: HttpBangumiSearchClient(
            client: MockClient((_) async => page(1)),
          ),
        );
        final result = await store.refreshEpisodeCatalog(12);
        var projected = false;
        final pending = loadStreamWorkDetail(
          store: store,
          subject: const BangumiSubjectCandidate(
            id: 12,
            name: 'Test',
            nameCn: '',
          ),
          pendingCatalog: gate.future,
          localChaptersLoader: (_, _, _) async {
            projected = true;
            return [];
          },
        );
        if (change == 'switch') {
          await settings.setBangumiBaseUrl(root);
        } else {
          store.clearMemoryCache();
        }
        gate.complete(result);
        final model = await pending;
        expect(projected, isFalse);
        expect(model.allChapters, isEmpty);
      });
    }
    test('RT-12 older parameter refresh cannot overwrite newer commit', () async {
      final first = Completer<http.Response>();
      final sent = Completer<void>();
      final store = BangumiDiscoveryStore(
        diskCache: BangumiDiscoveryCache(directory: temp()),
        client: HttpBangumiSearchClient(
          client: MockClient((r) async {
            if (sent.isCompleted) return page(2);
            sent.complete();
            return first.future;
          }),
        ),
      );
      final older = store.refreshEpisodeCatalog(12, knownCount: 1);
      await sent.future;
      final latest = await store.refreshEpisodeCatalog(12, knownCount: 2);
      first.complete(page(1));
      await older;
      expect(store.readEpisodeCatalog(12)?.value.episodes.single.externalId, 2);
      expect(store.readEpisodeCatalog(12)?.fetchedAt, latest.snapshot?.fetchedAt);
      store.clearMemoryCache();
      final disk = await store.readCachedEpisodeCatalog(12);
      expect(disk?.value.episodes.single.externalId, 2);
      expect(
        disk?.fetchedAt.isAtSameMomentAs(latest.snapshot!.fetchedAt),
        isTrue,
      );
    });
  });

  group('cache revision network switch and marker recovery', () {
    setUp(() {
      final old = VelaNetworkSettingsStore.instance;
      addTearDown(() => VelaNetworkSettingsStore.instance = old);
      VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
        persistToDisk: false,
      );
    });
    VelaNetworkSettingsStore getSettings() => VelaNetworkSettingsStore.instance;
    test('RT2-01 switch during proxy resolution prevents dispatch', () async {
      final resolver = _DelayedResolver();
      final client = VelaHttpClientFactory.create(
        resolver: resolver,
        bangumi: true,
      );
      addTearDown(client.close);
      final recorder = _DispatchRecorder();
      await HttpOverrides.runZoned(
        () async {
          final cache = RecentThumbCache(
            dataDir: VelaDataDir.resolve({'LOCALAPPDATA': temp().path}),
            coverClient: client,
          );
          addTearDown(cache.close);
          final pending = cache.ensureRemoteCover(
            deriveThumbnailCacheKey(historyUrl),
            historyUrl,
          );
          await resolver.entered.future;
          await getSettings().setBangumiBaseUrl(root);
          resolver.release.complete(ResolvedProxy.direct);
          expect(await pending, isNull);
          expect(recorder.hits, isEmpty);
          await expectLater(
            client.get(Uri.parse(historyUrl)),
            throwsA(isA<http.RequestAbortedException>()),
          );
          await expectLater(
            client.get(Uri.parse('$root/control.jpg')),
            throwsA(isA<SocketException>()),
          );
        },
        createHttpClient: (_) => recorder,
      );
      expect(recorder.hits, [Uri.parse('$root/control.jpg')]);
    });
    test(
      'RT2-02 switch aborts first hop and forbids external redirect',
      () async {
        final sent = Completer<bool>();
        final release = Completer<void>();
        var aborted = false;
        final hits = <String>[];
        final cache = RecentThumbCache(
          dataDir: VelaDataDir.resolve({'LOCALAPPDATA': temp().path}),
          coverClient: MockClient.streaming((r, _) async {
            hits.add(r.url.host);
            (r as http.AbortableRequest).abortTrigger!.then(
              (_) => aborted = true,
            );
            sent.complete(r.followRedirects);
            await release.future;
            if (r.followRedirects && !aborted) hits.add('outside.example');
            return http.StreamedResponse(
              const Stream.empty(),
              302,
              headers: {'location': 'https://outside.example/cover'},
            );
          }),
        );
        addTearDown(cache.close);
        final pending = cache.ensureRemoteCover(
          deriveThumbnailCacheKey(historyUrl),
          historyUrl,
        );
        final redirects = await sent.future;
        await getSettings().setBangumiBaseUrl(root);
        await Future<void>.delayed(Duration.zero);
        final cancelledBeforeResponse = aborted;
        release.complete();
        expect(await pending, isNull);
        expect(hits, ['lain.bgm.tv']);
        expect(redirects, isFalse);
        expect(cancelledBeforeResponse, isTrue);
      },
    );
    for (final bad in [
      {'proxyMode': 42},
      {'BangumiBaseUrl': root},
      {'bangumi_base_url': root},
      {
        'streamSourceRoutes': {'rule': 42},
      },
    ]) {
      test('RT2-03 reject malformed partial settings $bad', () async {
        final f = File('${temp().path}/network.json')
          ..writeAsStringSync(
            jsonEncode({'streamRuleProxyMode': 'direct', ...bad}),
          );
        final store = VelaNetworkSettingsStore.instance =
            VelaNetworkSettingsStore(filePath: f.path);
        var hits = 0;
        final client = HttpBangumiSearchClient(
          client: MockClient((_) async {
            hits++;
            return page(1);
          }),
        );
        await client.fetchEpisodeCatalog(12);
        expect(hits, 0);
        expect(store.loadState, NetworkLoadState.corruptReadError);
        await store.setProxyMode(VelaProxyMode.direct);
        expect(store.corrupt, isTrue);
        final restarted = VelaNetworkSettingsStore(filePath: f.path);
        await restarted.load();
        expect(restarted.corrupt, isTrue);
        await store.resetBangumiBaseUrl();
        expect(store.corrupt, isFalse);
      });
    }
    testWidgets('RT2-04 change rule route during cold load keeps custom root', (
      tester,
    ) async {
      final f = File('${temp().path}/network.json')
        ..writeAsStringSync(jsonEncode({'bangumiBaseUrl': root}));
      final store = VelaNetworkSettingsStore(filePath: f.path);
      await tester.binding.setSurfaceSize(const Size(1200, 1800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: VelaAppearanceScope(
            tokens: VelaVisualTokens.fromPreferences(
              AppearancePreferences.defaults,
            ),
            child: Scaffold(
              body: NetworkSettingsPane(
                settingsStore: store,
                discoveryCache: BangumiDiscoveryCache(directory: temp()),
                proxyResolver: WindowsProxyResolver(
                  environment: const {},
                  isWindowsOverride: false,
                ),
              ),
            ),
          ),
        ),
      );
      expect(store.loading, isTrue);
      await tester.tap(find.byKey(const ValueKey('stream-rule-direct')));
      for (var i = 0; i < 60; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
        if (store.value.streamRuleProxyMode == StreamRuleProxyMode.direct) break;
      }
      expect(store.value.streamRuleProxyMode, StreamRuleProxyMode.direct);
      expect(store.value.bangumiBaseUrl, root);
      final restarted = VelaNetworkSettingsStore(filePath: f.path);
      unawaited(restarted.load());
      for (var i = 0; i < 80 && restarted.loading; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      expect(restarted.loadState, NetworkLoadState.valid);
      expect(restarted.value.bangumiBaseUrl, root);
      expect(restarted.value.streamRuleProxyMode, StreamRuleProxyMode.direct);
    });
    test('RT2-06 later Legacy cannot truncate concurrent 200 commit', () async {
      final sent = Completer<void>(), legacy = Completer<void>();
      final first = Completer<http.Response>(),
          second = Completer<http.Response>();
      final rows = List.generate(100, (i) => ep(i + 1));
      final store = BangumiDiscoveryStore(
        client: HttpBangumiSearchClient(
          client: MockClient((r) async {
            if (!sent.isCompleted) {
              sent.complete();
              return first.future;
            }
            if (r.url.host == 'next.bgm.tv') return http.Response('{}', 200);
            if (r.url.path.endsWith('/ep')) {
              legacy.complete();
              return second.future;
            }
            if (r.url.queryParameters['offset'] == '100') {
              return http.Response(
                jsonEncode({
                  'total': 200,
                  'data': List.generate(100, (i) => ep(i + 101)),
                }),
                200,
              );
            }
            return http.Response('', 503);
          }),
        ),
      );
      final old = store.refreshEpisodeCatalog(12, knownCount: 1);
      await sent.future;
      final later = store.refreshEpisodeCatalog(12, knownCount: 2);
      await legacy.future;
      first.complete(
        http.Response(jsonEncode({'total': 200, 'data': rows}), 200),
      );
      expect((await old).value!.episodes, hasLength(200));
      second.complete(http.Response(jsonEncode({'id': 12, 'eps': rows}), 200));
      final result = await later;
      expect(result.status, BangumiFetchStatus.partial);
      expect(result.value!.episodes, hasLength(200));
      expect(store.readEpisodeCatalog(12)!.value.episodes, hasLength(200));
    });
    const candidate = BangumiSubjectCandidate(id: 12, name: 'A', nameCn: '');
    const feed = BangumiSubjectPage(
      items: [candidate],
      total: 1,
      offset: 0,
      limit: 20,
      status: BangumiFetchStatus.complete,
      issue: null,
    );
    test(
      'RT2-07 failed marker still deletes old files and reports failure',
      () async {
        final dir = temp();
        final cache = BangumiDiscoveryCache(directory: dir);
        await cache.writeSubjectPage('popular:20:0', feed);
        expect((await cache.stats()).entryCount, 1);
        expect(await _coldFeedExists(dir.path), isTrue);
        Directory('${dir.path}/.generation').createSync();
        expect(await cache.clear(), isFalse);
        expect(cache.clearFailures, greaterThan(0));
        expect((await cache.stats()).entryCount, 0);
        Directory('${dir.path}/.generation').deleteSync();
        expect(await _coldFeedExists(dir.path), isFalse);
        expect(await cache.clear(), isTrue);
      },
    );
    testWidgets('RT2-07 settings reports incomplete and successful clears', (
      tester,
    ) async {
      final dir = temp();
      final disk = BangumiDiscoveryCache(directory: dir);
      final blocker = Directory('${dir.path}/.generation')..createSync();
      final messages = <String>[];
      await tester.binding.setSurfaceSize(const Size(1200, 2400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: VelaAppearanceScope(
            tokens: VelaVisualTokens.fromPreferences(
              AppearancePreferences.defaults,
            ),
            child: Scaffold(
              body: NetworkSettingsPane(
                discoveryCache: disk,
                onToast: messages.add,
                proxyResolver: WindowsProxyResolver(
                  environment: const {},
                  isWindowsOverride: false,
                ),
              ),
            ),
          ),
        ),
      );
      for (final success in [false, true]) {
        if (success) blocker.deleteSync();
        messages.clear();
        final button = find.byKey(const ValueKey('network-clear-cache'));
        await tester.ensureVisible(button);
        await tester.tap(button);
        for (var i = 0; i < 80 && messages.isEmpty; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
        }
        expect(
          messages.single,
          success ? equals('已清除发现页本地缓存') : contains('未完全清除'),
        );
      }
      await tester.pumpWidget(const SizedBox());
    });
    test('RT2-14 cold offline reads wait for the saved source', () async {
      final dir = temp();
      await BangumiDiscoveryCache(directory: dir).writeSubjectPage('popular:20:0', feed);
      final file = File('${temp().path}/network.json')
        ..writeAsStringSync(jsonEncode({'bangumiBaseUrl': root}));
      final cold = VelaNetworkSettingsStore.instance =
          VelaNetworkSettingsStore(filePath: file.path);
      final cache = BangumiDiscoveryCache(directory: dir);
      final page = cache.readSubjectPage('popular:20:0');
      expect(await cache.offlineSubjects(), isEmpty);
      expect(await page, isNull);
      expect(cold.value.bangumiBaseUrl, root);
    });
    test(
      'RT2-14 isolate season popular and calendar including offline index',
      () async {
        final dir = temp();
        final a = BangumiDiscoveryCache(directory: dir);
        const keys = ['season:2026-4:20:0', 'popular:20:0'];
        for (final key in keys) {
          await a.writeSubjectPage(key, feed);
        }
        await a.writeCalendar(
          'calendar',
          const BangumiCalendarResult(
            days: [
              BangumiCalendarDay(
                weekdayId: 1,
                weekdayCn: '',
                weekdayEn: '',
                weekdayJa: '',
                items: [candidate],
              ),
            ],
            status: BangumiFetchStatus.complete,
            issue: null,
          ),
        );
        expect(await a.offlineSubjects(), contains(12));
        await getSettings().setBangumiBaseUrl(root);
        final b = BangumiDiscoveryCache(directory: dir);
        for (final key in keys) {
          expect(await b.readSubjectPage(key), isNull);
        }
        expect(await b.readCalendar('calendar'), isNull);
        expect(await b.offlineSubjects(), isEmpty);
        expect(await a.offlineSubjects(), isEmpty);
        await getSettings().resetBangumiBaseUrl();
        for (final f in dir.listSync().whereType<File>()) {
          final doc = jsonDecode(f.readAsStringSync()) as Map;
          expect(doc.remove('sourcePolicyHash'), isNotNull);
          f.writeAsStringSync(jsonEncode(doc));
        }
        for (final key in keys) {
          expect(await b.readSubjectPage(key), isNull);
        }
        expect(await b.readCalendar('calendar'), isNull);
      },
    );
    test('RT2-13 failed task cannot poison subsequent writes or clear', () async {
      final dir = temp();
      final cache = BangumiDiscoveryCache(directory: dir);
      final result = await HttpBangumiSearchClient(
        client: MockClient((_) async => page(1)),
      ).fetchEpisodeCatalog(12);
      expect(result.isComplete, isTrue);
      await cache.writeEpisodes(
        result,
        'policy',
        DateTime.now(),
        () => throw const FormatException(),
      );
      await cache.writeEpisodes(result, 'policy', DateTime.now(), () => true);
      expect(await cache.readEpisodes(12, 'policy'), isNotNull);
      expect(await cache.clear(), isTrue);
      expect((await cache.stats()).entryCount, 0);
    });
    for (final raw in ['', 'oops']) {
      test('RT2-13 repair marker "$raw" and recover queue', () async {
        final dir = temp();
        final marker = File('${dir.path}/.generation')..writeAsStringSync(raw);
        final cache = BangumiDiscoveryCache(directory: dir);
        final store = BangumiDiscoveryStore(
          diskCache: cache,
          client: HttpBangumiSearchClient(
            client: MockClient((_) async => page(1)),
          ),
        );
        expect((await store.refreshEpisodeCatalog(12)).isComplete, isTrue);
        expect(store.readEpisodeCatalog(12), isNotNull);
        expect(int.parse(marker.readAsStringSync()), greaterThan(0));
        await cache.writeSubjectPage('popular:20:0', feed);
        expect(await cache.readSubjectPage('popular:20:0'), isNotNull);
        await cache.clear();
        expect(cache.clearFailures, 0);
        expect((await cache.stats()).entryCount, 0);
      });
    }
  });

  group('cross-isolate cache generation and multi-store commit guards', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    setUp(() {
      final old = VelaNetworkSettingsStore.instance;
      VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
        persistToDisk: false,
      );
      addTearDown(() {
        StreamRuleRoute.clear();
        VelaNetworkSettingsStore.instance = old;
      });
    });
    for (final key in ['season', 'popular', 'calendar']) {
      for (final force in [false, true]) {
        test('RT6-06 cold $key request cannot overwrite G1, force=$force', () async {
          final dir = temp();
          final gate = Completer<http.Response>(), started = Completer<void>();
          final cache = BangumiDiscoveryCache(directory: dir);
          BangumiDiscoveryStore store() => BangumiDiscoveryStore(
            diskCache: cache,
            client: HttpBangumiSearchClient(
              client: MockClient((_) {
                started.complete();
                return gate.future;
              }),
            ),
          );
          final old = _refreshFeed(key, store(), force: force);
          await started.future.timeout(const Duration(seconds: 3));
          await _replaceFeed(dir.path, key);
          final file = dir.listSync().whereType<File>().singleWhere((f) => f.path.endsWith('.json'));
          final before = await file.readAsString();
          gate.complete(_feed(key, 101));
          final result = await old;
          expect(await file.readAsString(), before);
          expect(result.issue, BangumiFetchIssue.cancelled);
          expect((await _refreshFeed(key, store())).id, 202);
        });
      }
    }
    test('RT5-06 stale G0 Legacy cannot replace G1 after another isolate clears', () async {
      final dir = temp();
      final b = BangumiDiscoveryCache(directory: dir);
      BangumiEpisodeCatalog catalog(int count) => BangumiEpisodeCatalog(
        subjectId: 12,
        status: BangumiFetchStatus.complete,
        issue: null,
        expectedTotal: count,
        fromLegacy: count == 100,
        episodes: [
          for (var i = 1; i <= count; i++)
            BangumiEpisodeEntry(
              externalId: i,
              type: 0,
              rawSort: i,
              displayNumber: '$i',
              title: 'ep$i',
              order: i - 1,
            ),
        ],
      );
      final legacy = catalog(100);
      await b.writeEpisodes(legacy, 'policy', DateTime.now(), () => true);
      expect((await b.readEpisodes(12, 'policy'))!.value.episodes, hasLength(100));
      await _commitNewGeneration(dir.path, catalog(200));
      final file = dir.listSync().whereType<File>().singleWhere((f) => f.path.endsWith('.json'));
      final before = await file.readAsString();
      await b.writeEpisodes(legacy, 'policy', DateTime.now(), () => true);
      expect(await _coldCount(dir.path), 200);
      expect(await file.readAsString(), before);
      expect((await b.readEpisodes(12, 'policy'))!.value.episodes, hasLength(200));
    });
    test(
      'RT3-03 independent stores cannot truncate a shared episode file',
      () async {
        final dir = temp();
        final gate = Completer<http.Response>(), pending = Completer<void>();
        BangumiDiscoveryStore make(bool weak) => BangumiDiscoveryStore(
          diskCache: BangumiDiscoveryCache(directory: dir),
          client: HttpBangumiSearchClient(
            client: MockClient((r) async {
              if (!weak) {
                final start = int.parse(r.url.queryParameters['offset'] ?? '0');
                return http.Response(
                  jsonEncode({
                    'total': 200,
                    'data': List.generate(100, (i) => ep(start + i + 1)),
                  }),
                  200,
                );
              }
              if (r.url.host == 'next.bgm.tv') return http.Response('{}', 200);
              if (r.url.path.endsWith('/ep')) {
                pending.complete();
                return gate.future;
              }
              return http.Response('', 503);
            }),
          ),
        );
        final a = make(false), b = make(true);
        final weak = b.refreshEpisodeCatalog(12);
        await pending.future.timeout(const Duration(seconds: 3));
        expect(
          (await a.refreshEpisodeCatalog(12)).value!.episodes,
          hasLength(200),
        );
        gate.complete(
          http.Response(
            jsonEncode({'id': 12, 'eps': List.generate(100, (i) => ep(i + 1))}),
            200,
          ),
        );
        final result = await weak;
        expect(
          (await make(false).readCachedEpisodeCatalog(12))!.value.episodes,
          hasLength(200),
        );
        expect(result.status, BangumiFetchStatus.partial);
        expect(result.value!.episodes, hasLength(200));
      },
    );
    test('RT3-06 rule routes preserve an in-flight metadata refresh', () async {
      final started = Completer<void>(), response = Completer<http.Response>();
      final store = BangumiDiscoveryStore(
        client: HttpBangumiSearchClient(
          client: MockClient((_) {
            started.complete();
            return response.future;
          }),
        ),
      );
      final settings = VelaNetworkSettingsStore.instance;
      final scope = store.scope;
      final refresh = store.refreshEpisodeCatalog(12);
      await started.future;
      await settings.mutate(
        (current) => current.copyWith(
          streamSourceRoutes: {'test': StreamSourceNetworkRoute.direct},
        ),
      );
      await settings.mutate(
        (current) =>
            current.copyWith(streamRuleProxyMode: StreamRuleProxyMode.direct),
      );
      expect(store.scope, scope);
      response.complete(page(1));
      expect((await refresh).status, BangumiFetchStatus.complete);
      expect(store.readEpisodeCatalog(12)!.value.episodes.single.externalId, 1);
      await settings.setProxyMode(VelaProxyMode.direct);
      expect(store.scope, isNot(scope));
      expect(store.readEpisodeCatalog(12), isNull);
    });
  });
}
