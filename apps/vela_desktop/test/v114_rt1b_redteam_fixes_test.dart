import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/recent_thumb_cache.dart';
import 'package:vela_desktop/src/ui/bangumi_rebind_dialog.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/workspace.dart';
import 'package:vela_desktop/src/ui/workspace/stream_cover_image.dart';
import 'package:vela_core/vela_core.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/app/stream_directory_discovery.dart'
    show streamRuleWorkId;
import 'package:vela_desktop/src/app/stream_discovery/playback_session_runtime.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/app/stream_partition_binding.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/stream_source_probe_pool.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/workspace/stream_resume_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/navigation.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';
import 'package:vela_desktop/src/ui/workspace/work_source_probe_sheet.dart';

import 'stream_session_binding_test.dart' show streamFixtures;
import 'v114_stream_direct_episode_play_test.dart' show directProbeFixtures;

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/bangumi_discovery_cache.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/stream_cover_cache.dart';
import 'package:vela_desktop/src/quality/network_settings.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_binding.dart';

const root = 'https://mirror.example.org/bgm';
Map<String, Object> ep(int n) => {'name': 'ep', 'id': n, 'sort': n, 'type': 0};
http.Response page(int id) => http.Response(
  jsonEncode({
    'total': 1,
    'data': [ep(id)],
  }),
  200,
);
Directory temp() {
  final d = Directory.systemTemp.createTempSync();
  addTearDown(() => d.delete(recursive: true));
  return d;
}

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

void main() {
  streamCases();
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
}

void streamCases() {
  for (final scenario in [
    'RT-13 discovery row',
    'RT-13 discovery play',
    'RT-13 detail row',
    'RT-13 detail play',
    'RT-14 localOnly',
    'RT-14 change mode',
    'RT-14 chapter',
    'RT-15 rule',
    'RT-18 movie',
  ]) {
    testWidgets(scenario, (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final store = directProbeFixtures.store();
      final rules = StreamRuleBindingController(
        readSnapshot: store.readRuleSnapshot,
        writeSnapshot: store.writeRuleSnapshot,
      );
      await rules.initialize();
      rules.previewImport([
        jsonEncode(
          directProbeFixtures.rule(name: 'Rule', host: 'alpha', webview: true),
        ),
      ]);
      expect(await rules.confirmImport(), isTrue);
      rules.dispose();
      final movie = scenario == 'RT-18 movie';
      final paths = <String>[];
      final wait = Completer<void>();
      final client = directProbeFixtures.client((r) async {
        paths.add(r.uri.path);
        final search = r.uri.path.endsWith('/search');
        if (!search) await wait.future;
        final html = search
            ? "<root><li class='hit'><span class='name'>Test Show</span><a href='/work/2'>go</a></li></root>"
            : "<root><div class='road'><a href='/play/7'>${movie ? '正片' : '第7集'}</a></div></root>";
        return StreamRuleHttpResult.success(
          StreamRuleTransportResponse(
            statusCode: 200,
            bodyText: html,
            finalUri: r.uri,
          ),
        );
      });
      final discovery = scenario.startsWith('RT-13 discovery');
      final controller = StreamWorkspaceController();
      if (!discovery) {
        controller.openSubject(
          const BangumiSubjectCandidate(id: 12, name: 'Test Show', nameCn: ''),
        );
      }
      final opened = <StreamPlayIntent>[];
      final late = Completer<http.Response>();
      if (scenario == 'RT-15 rule') {
        late.complete(
          http.Response(
            jsonEncode({
              'total': 1,
              'data': [ep(7)],
            }),
            200,
          ),
        );
      }
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StreamWorkspace(
              controller: controller,
              workspaceStore: store,
              sourceProbePool: StreamSourceProbePool(httpClient: client),
              storeFactory: () => BangumiDiscoveryStore(
                client: HttpBangumiSearchClient(
                  client: MockClient(
                    (r) async => r.url.path.endsWith('/episodes')
                        ? late.future
                        : http.Response(
                            movie
                                ? '{"id":12,"type":2,"name":"Test Show","platform":"movie","eps":1}'
                                : '{"id":12,"type":2,"name":"Test Show","platform":"TV","eps":12}',
                            200,
                          ),
                  ),
                ),
              ),
              onPlayRequest: (_) {},
              onPlayIntent: (i) async {
                opened.add(i);
              },
            ),
          ),
        ),
      );
      Future<void> settle() async {
        for (var i = 0; i < 7; i++) {
          await tester.pump(const Duration(milliseconds: 60));
        }
      }

      await settle();
      final state = tester.state<StreamNavigationState>(
        find.byType(StreamWorkspace),
      );
      WorkDetailView view() =>
          tester.widget<WorkDetailView>(find.byType(WorkDetailView));
      void select(int n) => tester
          .state<WorkDetailViewState>(find.byType(WorkDetailView))
          .tapChapter(
            view().model.allChapters.firstWhere((c) => c.episodeNumber == n),
          );
      if (!movie && !discovery) select(7);
      if (scenario.endsWith('localOnly')) {
        view().onSourceModeChanged!(WorkSourceMode.localOnly);
      }
      await settle();
      unawaited(
        discovery
            ? state.searchSources('Test Show')
            : state.openWorkSourceProbeSheet(),
      );
      await settle();
      if (scenario.endsWith('localOnly')) {
        expect(paths, isEmpty);
        expect(find.byType(WorkSourceProbeSheet), findsNothing);
      } else {
        if (scenario == 'RT-15 rule') {
          final raw = store.ruleSnapshot!;
          final changed =
              jsonDecode(raw.replaceAll('VelaFixture', 'OtherFixture')) as Map;
          (changed['rules'][0]['document'] as Map).remove('version');
          final parsed = StreamRuleBindingSnapshot.parseSnapshot(
            jsonEncode(changed),
          );
          final old = StreamRuleBindingSnapshot.parseSnapshot(raw)
              .enabledSources
              .single;
          expect(parsed.enabledSources.single.ruleId, old.ruleId);
          expect(parsed.enabledSources.single.version, isNot(old.version));
          store.ruleSnapshot = parsed.toJsonString();
          expect(store.ruleSnapshot, isNot(raw));
        }
        final key = scenario.endsWith('row')
            ? 'work-source-probe-item-'
            : 'work-source-probe-play-';
        await tester.tap(
          find.byWidgetPredicate((w) => w.key.toString().contains(key)),
        );
        await settle();
        if (scenario.endsWith('mode') || scenario.endsWith('chapter')) {
          expect(paths, contains('/work/2'));
          if (scenario.endsWith('mode')) {
            view().onSourceModeChanged!(WorkSourceMode.localOnly);
          } else {
            select(8);
          }
        }
        wait.complete();
        await settle();
        if (discovery) expect(find.byType(WorkDetailView), findsOneWidget);
        final shouldPlay = movie ||
            scenario.startsWith('RT-13 detail') ||
            scenario == 'RT-13 discovery play';
        expect(opened, hasLength(shouldPlay ? 1 : 0));
        if (movie) {
          final chapter = opened.single.chapters.single;
          expect(chapter.query.kind.name, 'movie');
          expect(chapter.query.episodeNumber, isNull);
          expect(chapter.query.singleFeature, isTrue);
          expect(chapter.episode.episodeKey, endsWith(':movie:1'));
        }
        if (scenario.endsWith('chapter')) {
          expect(state.selectedWorkChapterKey, endsWith(':main:8'));
        }
        if (scenario.endsWith('mode')) {
          expect(view().model.allChapters, hasLength(12));
        }
        if (scenario == 'RT-15 rule') expect(state.notice, contains('重新选择'));
      }
      if (!late.isCompleted) late.complete(http.Response('', 404));
      await settle();
      await tester.pumpWidget(const SizedBox());
    });
  }
  test(
    'RT-16 stable discriminator separates same path and ignores signatures',
    () {
      final rule = streamFixtures.rule(name: 'Rule', host: 'alpha');
      String id(String query, {String? source}) => streamRuleWorkId(
        rule,
        StreamRuleSearchItem(
          name: 'Show',
          source: source,
          url: Uri.parse('https://alpha.example.test/detail?$query'),
        ),
        2,
      );
      expect(id('id=1&sign=a&expires=100'), id('token=b&id=1'));
      expect(id('id=1'), isNot(id('id=2')));
      expect(id('', source: 'item1'), isNot(id('', source: 'item2')));
    },
  );
  test('RT-17 S02E01 resolves sort 13 only on matching partition', () async {
    final repo = await SqliteLibraryRepository.open(
      VelaDataDir.resolve({'LOCALAPPDATA': temp().path}),
    );
    addTearDown(repo.close);
    const work = 'bangumi:12';
    StreamIdentity identity(String key, String source) => StreamIdentity(
      episode: LogicalEpisodeKey(work, key),
      sourceKey: (
        endpointId: 'stream-rule:$source',
        providerItemId: 'stream:one',
      ),
      assetRevision: 'rev',
      bindingRevision: 'bind',
    );
    final prior = identity(provisionalEpisodeKey(work, 2, 1), 'a');
    expect(
      await repo.writeStreamProgress(
        identity: prior,
        positionMs: 70000,
        durationMs: 1500000,
        watchedMs: 70000,
        completed: false,
        revision: 1,
        expectedRevision: 0,
        updatedAt: DateTime.now(),
      ),
      isTrue,
    );
    final model = await loadStreamWorkDetail(
      store: BangumiDiscoveryStore(
        client: HttpBangumiSearchClient(
          client: MockClient((_) async => page(13)),
        ),
      ),
      subject: const BangumiSubjectCandidate(
        id: 12,
        name: 'Show S2',
        nameCn: '',
      ),
      sharedSources: [
        WorkPlaySourceViewData(
          sourceId: encodeStreamRuleSourceId('a', '7'),
          displayName: 'Rule',
          isLocal: false,
        ),
      ],
      resumeLoader: StreamResumeBinding.repository(repo).workResumeLoader,
    );
    final row = model.allChapters.single;
    expect(row.seasonNumber, 2);
    expect(row.seasonEpisodeNumber, 1);
    expect(model.resume.chapterKey, row.chapterKey);
    expect(model.resume.knownCut, isFalse);
    expect(provisionalResumeNumber(2, 13, 13, 1), 1);
    expect(provisionalResumeNumber(null, 13, 13, 1), isNull);
    expect(provisionalResumeNumber(2, 13, 14, 1), isNull);
    final binding = StreamPartitionBinding(
      repositoryResolver: () async => repo,
    );
    for (final source in ['a', 'b']) {
      final real = identity(row.chapterKey, source);
      StreamPartitionBinding.attachProvisional(
        real,
        season: row.seasonNumber,
        number: row.seasonEpisodeNumber!,
      );
      expect(
        (await binding.readStreamPartition(real))?.positionMs,
        source == 'a' ? 70000 : null,
      );
    }
  });
  test('RT-18 persisted provisional movie restores unnumbered query', () async {
    const work = 'bangumi:12';
    final key = LogicalEpisodeKey(
      work,
      provisionalEpisodeKey(work, null, 1, movie: true),
    );
    final entry = RecentWatchEntry(
      locator: encodeStreamRecentLocator(key),
      displayTitle: '正片',
      bangumiChineseTitle: 'Test Film',
      episodeKey: key.episodeKey,
      lastPosition: Duration.zero,
      duration: const Duration(minutes: 90),
      lastOpenedAt: DateTime.now(),
      bangumiSubjectId: 12,
    );
    final path = '${temp().path}/history.json';
    await LocalWatchHistoryStore(stateFilePath: path).upsert(entry);
    final history = LocalWatchHistoryStore(stateFilePath: path);
    await history.load();
    final restored = history.findByLocator(entry.locator)!;
    expect(restored.hasStreamIdentityConflict, isFalse);
    final parsed = parseStreamRecentLocator(restored.locator)!;
    final chapter = buildStreamRecentChapters(
      [restored],
      restored,
      LogicalEpisodeKey(parsed.seriesId, parsed.episodeKey),
    ).single;
    expect(chapter.query.singleFeature, isTrue);
    expect(chapter.query.kind.name, 'movie');
    expect(chapter.query.episodeNumber, isNull);
  });
}
