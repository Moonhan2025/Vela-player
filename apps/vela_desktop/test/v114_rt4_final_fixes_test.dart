import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart' show VelaDesktopApp;
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_media_lease.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart'
    show StreamTransport, StreamAddressPolicy;
import 'package:vela_desktop/src/media/webview_media_sniffer.dart';
import 'package:vela_desktop/src/app/stream_play/probe_coordinator.dart'
    show catalogRuleRevision;
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/media/bangumi_discovery_cache.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart'
    show StreamRuleRoute;
import 'package:vela_desktop/src/media/stream_repository_index.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/stream_source_probe_pool.dart';
import 'package:vela_desktop/src/quality/network_settings.dart';
import 'package:vela_desktop/src/quality/vela_http_client_factory.dart' show ProxyUnavailable;
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart' show StreamRuleSnapshotSaveOutcome;
import 'package:vela_desktop/src/ui/workspace/stream_repository_view.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_source_snapshot_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/navigation.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';
import 'package:vela_desktop/src/ui/workspace/work_source_probe_sheet.dart';

import 'stream_session_binding_test.dart' show streamFixtures;
import 'stream_play_request_test.dart' as play;
import 'stream_startup_speedup_s1_test.dart' show Sniffer;
import 'v114_rt1b_redteam_fixes_test.dart' show temp, ep, page, root;
import 'v114_stream_direct_episode_play_test.dart' show directProbeFixtures;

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

class _InteractiveSniffer extends Sniffer {
  final challenges = StreamController<WebViewChallengeEvent>.broadcast();
  String? shown;

  @override
  Stream<WebViewChallengeEvent> get challengeRequired => challenges.stream;

  @override
  Future<bool> showChallengeWindow(String sessionId) async {
    shown = sessionId;
    return true;
  }
}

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

  for (final disabled in [true, false]) {
    test('RT6-12 inline WebView rejects changed rule, disabled=$disabled', () async {
      final f = streamFixtures;
      final sniffer = _InteractiveSniffer();
      addTearDown(sniffer.challenges.close);
      final h = await f.start(sniffer: sniffer);
      addTearDown(h.close);
      h.server.playPageOverride = '<html>no static media</html>';
      final rule = f.rule(name: 'Webview Rule', host: 'alpha', webview: true);
      final session = h.controller.streamPlaybackSession;
      var latest = [rule];
      session.streamSessionBinding.readEnabledRules = () async => latest;
      final task = h.controller.openStreamPlay(f.intent(rules: [rule]));
      await f.wait(() => sniffer.started.isNotEmpty);
      final id = sniffer.started.single;
      sniffer.challenges.add(WebViewChallengeEvent(sessionId: id, url: rule.baseUri));
      await f.wait(() => session.streamWebViewChallenge.value != null);
      await session.openStreamWebViewChallenge();
      expect(sniffer.shown, id);
      final d = rule.document;
      final changed = streamRuleCompiler
          .compile(
            StreamRuleDocument(
              id: d.id,
              name: d.name,
              version: d.version,
              enabled: true,
              baseUrl: d.baseUrl,
              payload: {...d.payload, 'userAgent': 'replacement'},
            ),
          )
          .compiled!;
      expect(catalogRuleRevision(changed), isNot(catalogRuleRevision(rule)));
      latest = disabled ? [] : [changed];
      sniffer.pending.complete(
        const WebViewSniffResult.found(
          mediaUrl: 'https://media.cdn.test/ep1.m3u8',
          mediaKind: StreamMediaKind.hls,
        ),
      );
      final result = await task;
      expect(h.backend.openRequests, isEmpty);
      expect(result.opened, isFalse);
      expect(result.message, contains('重新选择'));
      expect(h.leases.issued, greaterThan(0));
      expect(h.leases.releaseCalls, h.leases.issued);
    });
  }

  test('RT6-R4-02 confirmed real HLS reads uncached segment after route change', () async {
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
    final network = VelaNetworkSettingsStore.instance;
    await network.setProxyMode(VelaProxyMode.direct);
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    final hits = <String>[];
    upstream.listen((request) async {
      final path = request.uri.path;
      hits.add(path);
      if (path.endsWith('.m3u8')) {
        request.response.write('#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1.0,\nseg.ts\n#EXT-X-ENDLIST\n');
      } else {
        request.response.headers.contentType = ContentType('video', 'mp2t');
        request.response.add([10, 11, 12]);
      }
      await request.response.close();
    });
    final rule = play.fixtureCompile(play.fixtureRulePayload(name: 'HLS'));
    final route = StreamRuleRoute(rule);
    final policy = const StreamAddressPolicy.isolatedLoopbackForTesting(allowInsecureHttp: true)
        .forRule(route);
    late StreamPlayOpenHandoff opened;
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: [rule],
        work: play.fixtureWork(),
        episode: play.fixtureEpisode,
        addressPolicy: policy,
        httpClient: play.FakeRuleHttpClient(
          (r) => switch (r.uri.path) {
            '/r1/search' => play.fixtureOk(play.fixtureSearchBody('Target Work S2', '/r1/work/1')),
            '/r1/work/1' => play.fixtureOk(play.fixtureChapterBody()),
            _ => play.fixtureOk('<video src="/media/video.m3u8"></video>'),
          },
        ),
        leaseFactory: (grant, {required transport, required addressPolicy, required cancellation}) async {
          final media = StreamTransport(allowedHosts: {'127.0.0.1'}, addressPolicy: addressPolicy);
          addTearDown(media.close);
          final lease = await StreamMediaLease.start(
            transport: media,
            sourceUri: Uri.parse('http://127.0.0.1:${upstream.port}/media.m3u8'),
            prefetchInitialSegments: false,
            cancellation: cancellation,
          );
          return StreamPlayIssuedLease(uri: lease.manifestUri, release: lease.release);
        },
        open: (handoff) async {
          opened = handoff;
          handoff.onBackendOpen!();
          handoff.onFirstFrame!();
          return true;
        },
      ),
    );
    expect(result.openedSource, isNotNull, reason: hits.toString());
    addTearDown(opened.release);
    final manifest = await http.get(Uri.parse(opened.request.uri));
    final segment = const LineSplitter().convert(manifest.body).firstWhere((line) => line.startsWith('http'));
    expect(hits, isNot(contains('/seg.ts')));
    await network.mutate((s) => s.copyWith(streamRuleProxyMode: StreamRuleProxyMode.direct));
    StreamRuleRoute.clear();
    expect(route.current, isFalse);
    await expectLater(route.resolve(), throwsA(isA<ProxyUnavailable>()));
    final response = await http.get(Uri.parse(segment));
    expect(response.statusCode, 200);
    expect(response.bodyBytes, [10, 11, 12]);
    expect(hits, contains('/seg.ts'));
  });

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

  testWidgets('RT5-R4-01 rejected navigation keeps EP02 as the source picker and retry target', (tester) async {
    final f = streamFixtures;
    final h = (await tester.runAsync(() => f.start()))!;
    try {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      final rule = f.rule(name: 'locked', host: 'alpha');
      final base = f.intent(rules: [rule]);
      final first = StreamPlayIntent(
        workId: base.workId,
        chapters: base.chapters,
        selectedEpisode: base.selectedEpisode,
        rules: [rule],
        autoSelectSource: false,
        manualRuleId: rule.document.id,
        manualWorkIndex: 0,
        manualWorkKeyword: 'Target Work',
      );
      expect((await tester.runAsync(() => f.open(h, first)))!.opened, isTrue);
      final binding = h.controller.streamPlaybackSession.streamSessionBinding;
      await tester.pumpWidget(VelaDesktopApp(controller: h.controller, disposeController: false));
      await VelaNetworkSettingsStore.instance.mutate(
        (s) => s.copyWith(streamRuleProxyMode: StreamRuleProxyMode.direct),
      );
      final next = first.chapters.last.episode;
      await binding.openLogicalEpisode(next, automatic: false);
      expect(binding.navigationResult.value?.outcome, StreamSessionOutcome.selectionRequired);
      expect(binding.confirmedIntent?.selectedEpisode, first.selectedEpisode);
      expect(binding.lastIntent?.selectedEpisode, next);
      expect((await binding.retryLast()).outcome, StreamSessionOutcome.selectionRequired);
      expect(binding.lastIntent?.selectedEpisode, next);
      expect(h.backend.openRequests, hasLength(1));
      expect(h.leases.released, isEmpty);
      await tester.pump();
      await tester.tap(find.text('确认季集 / 换源'));
      await tester.pump();
      final picker = tester.widget<WorkSourceProbeSheet>(find.byType(WorkSourceProbeSheet));
      expect(picker.target?.episodeNumber, 2);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      // Drain SQLite callbacks queued in the widget zone while closing.
      var closed = false;
      late final Future<void> close;
      await tester.runAsync(() async {
        close = h.close().whenComplete(() => closed = true);
      });
      for (var i = 0; i < 200 && !closed; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(closed, isTrue);
      await tester.runAsync(() => close);
      await tester.binding.setSurfaceSize(null);
    }
  }, timeout: const Timeout(Duration(seconds: 15)));

  test('RT5-R4-02 automatic source loses its lease on a rule-only route change', () async {
    final f = streamFixtures;
    final h = await f.start();
    addTearDown(h.close);
    final gate = Completer<LogicalEpisodeKey?>();
    final intent = f.intent(
      rules: [f.rule(name: 'auto', host: 'alpha')],
      chapters: [
        f.chapter(catalogId: 801, episodeNumber: 1, title: '第二季 第1集', resolveLocal: () => gate.future),
      ],
    );
    final binding = h.controller.streamPlaybackSession.streamSessionBinding;
    final task = h.controller.openStreamPlay(intent);
    await f.wait(() => h.leases.issued == 1);
    await VelaNetworkSettingsStore.instance.mutate(
      (s) => s.copyWith(streamRuleProxyMode: StreamRuleProxyMode.direct),
    );
    final stillPending = binding.hasPendingOpen;
    gate.complete(null);
    expect((await task).opened, isFalse);
    expect(h.backend.openRequests, isEmpty);
    expect(stillPending, isFalse);
    await f.wait(() => h.leases.releaseCalls == 1);
    expect(h.leases.released, [1]);
  });

  testWidgets(
    'RT3-01 installed source mutates only its route during cold load',
    (tester) async {
      const saved = VelaNetworkSettings(
        proxyMode: VelaProxyMode.custom,
        customProxyUrl: 'http://proxy.invalid:8101',
        bangumiBaseUrl: root,
        streamRuleProxyMode: StreamRuleProxyMode.direct,
        streamSourceRoutes: {'other': StreamSourceNetworkRoute.proxy},
        bangumiImageFollowApi: true,
        bangumiAutoFallback: true,
        bangumiFallbackBaseUrl: 'https://alt.example.org',
      );
      final file = File('${temp().path}/network.json')
        ..writeAsStringSync(jsonEncode(saved.toJson()));
      final store = VelaNetworkSettingsStore.instance =
          VelaNetworkSettingsStore(filePath: file.path);
      final rule = streamFixtures.rule(name: 'alpha', host: 'alpha');
      await tester.binding.setSurfaceSize(const Size(1300, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final entry = const StreamRepositoryIndexParser()
          .parseJson(
            '[{"name":"alpha","version":"1","useNativePlayer":true,"antiCrawlerEnabled":false,"author":"fixture","lastUpdate":"2026-01-01"}]',
          )
          .entries
          .single;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StreamRepositoryView(
              model: StreamRepositoryViewModel(
                initialTab: StreamRepositoryTab.installed,
                installed: [
                  StreamRepositorySourceViewData(
                    repositoryId: 'a',
                    repositoryName: 'A',
                    entry: entry,
                    rule: rule,
                    duplicateHost: true,
                    deprecated: true,
                    installedVersion: '1',
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('跟随全局').hitTestable());
      await tester.pumpAndSettle();
      // FakeAsync holds the disk completion until the dropdown callback has run.
      unawaited(store.load());
      expect(store.loading, isTrue);
      await tester.tap(find.text('强制直连').hitTestable().last);
      await tester.pumpAndSettle();
      for (var n = 0; n < 100; n++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
        if (file.existsSync() &&
            file.readAsStringSync().contains(rule.document.id)) {
          break;
        }
      }
      final restarted = VelaNetworkSettingsStore(filePath: file.path);
      await tester.runAsync(restarted.load);
      expect(
        restarted.value.toJson(),
        saved
            .copyWith(
              streamSourceRoutes: {
                ...saved.streamSourceRoutes,
                rule.document.id: StreamSourceNetworkRoute.direct,
              },
            )
            .toJson(),
      );
    },
  );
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
  for (final cancelled in [true, false]) {
    test(
      'RT3-04 projection holds a lease, invalidate before confirmation: $cancelled',
      () async {
        final h = await streamFixtures.start();
        addTearDown(h.close);
        final rule = streamFixtures.rule(name: 'Projection', host: 'alpha');
        final release = Completer<LogicalEpisodeKey?>();
        final chapter = streamFixtures.chapter(
          catalogId: 801,
          episodeNumber: 1,
          title: '第二季 第1集',
          resolveLocal: () => release.future,
        );
        final store = BangumiDiscoveryStore(
          client: HttpBangumiSearchClient(
            client: MockClient((_) async => http.Response('', 503)),
          ),
        );
        final scope = store.scope;
        final intent = StreamPlayIntent(
          workId: chapter.episode.resolvedSeriesId,
          chapters: [chapter],
          selectedEpisode: chapter.episode,
          rules: [rule],
          detailScope: (
            scope: scope,
            changes: store.memoryChanges,
            isScopeStillValid: () => store.scope == scope,
          ),
        );
        final task = h.controller.openStreamPlay(intent);
        await streamFixtures.wait(() => h.leases.issued == 1);
        expect(h.backend.openRequests, isEmpty);
        if (cancelled) store.clearMemoryCache();
        release.complete(null);
        if (cancelled) {
          expect((await task).opened, isFalse);
          await streamFixtures.wait(() => h.leases.releaseCalls == 1);
          expect(h.leases.released, [1]);
          expect(h.backend.openRequests, isEmpty);
        } else {
          await streamFixtures.wait(() => h.backend.openRequests.isNotEmpty);
          h.backend.emitState(
            streamFixtures.video(
              h.backend.openRequests.last.uri,
              const Duration(seconds: 1),
            ),
          );
          expect((await task).opened, isTrue);
          store.clearMemoryCache();
          expect(
            h
                .controller
                .streamPlaybackSession
                .streamSessionBinding
                .hasActivePlayback,
            isTrue,
          );
          expect(h.leases.released, isEmpty);
        }
      },
    );
  }
  for (final cold in [true, false]) {
    test(
      'RT5-12 reject verification with ${cold ? "replaced SQLite rule after recent resume" : "no reader"}',
      () async {
        final f = streamFixtures;
        await VelaNetworkSettingsStore.instance.setProxyMode(VelaProxyMode.direct);
        final h = await f.start();
        addTearDown(h.close);
        final binding = h.controller.streamPlaybackSession.streamSessionBinding;
        final rule = f.rule(name: 'manual', host: 'beta');
        final first = f.rule(name: 'first', host: 'alpha');
        final repository = StreamSourceSnapshotBinding(repositoryResolver: () async => h.repo);
        Future<void> save(CompiledStreamRule manual) async {
          final snapshot = StreamRuleBindingSnapshot(
            rules: [
              for (final r in [first, manual])
                StreamRuleStoredRule(document: r.document, enabled: true, compiled: r),
            ],
          );
          // Recent playback may commit its verified timestamp during the edit.
          for (var attempt = 0; attempt < 3; attempt++) {
            final preview = await repository.preview((a) => a.copyWith(ruleBinding: snapshot));
            final saved = await repository.confirm(preview!);
            if (saved.outcome == StreamRuleSnapshotSaveOutcome.added) return;
            expect(saved.outcome, StreamRuleSnapshotSaveOutcome.conflict);
          }
          fail('Could not commit the fixture rules');
        }

        if (cold) {
          await save(rule);
          final key = f.intent(rules: [first]).selectedEpisode;
          final entry = RecentWatchEntry(
            locator: encodeStreamRecentLocator(key),
            displayTitle: 'Target Work 第二季 第1集',
            episodeKey: key.episodeKey,
            duration: const Duration(minutes: 24),
            lastPosition: Duration.zero,
            lastOpenedAt: DateTime.now(),
            bangumiSubjectId: 8,
            seriesKey: key.resolvedSeriesId,
            episodeNumber: 1,
            bangumiChineseTitle: 'Target Work 第二季',
          );
          await h.controller.historyStore.upsert(entry);
          final opening = h.controller.openRecentEntry(entry);
          await f.wait(() => h.backend.openRequests.isNotEmpty);
          h.backend.emitState(f.video(h.backend.openRequests.last.uri, const Duration(seconds: 1)));
          await opening;
          expect(binding.confirmedIntent?.selectedEpisode, key);
        } else {
          binding.readEnabledRules = null;
        }
        const channel = MethodChannel('vela/webview_sniffer');
        final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        var verified = false;
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method != 'capturePage' || call.arguments['mode'] != 'manual_verify') {
            return {'errorCode': 'navigation_failed'};
          }
          verified = true;
          h.server.playPageOverride = null;
          return {
            'status': 'verified',
            'userAgent': 'fixture-browser',
            'cookies': [
              {
                'name': 'session',
                'value': 'pass',
                'domain': rule.baseUri!.host,
                'path': '/',
                'secure': true,
                'httpOnly': true,
              },
            ],
          };
        });
        h.server.playPageOverride = '<form id="challenge-form">Verify you are human</form>';
        final base = binding.confirmedIntent ?? f.intent(rules: [rule]);
        final task = binding.navigate(
          StreamPlayIntent(
            workId: base.workId,
            chapters: base.chapters,
            selectedEpisode: base.selectedEpisode,
            rules: base.rules,
            manualRuleId: rule.document.id,
          ),
        );
        await f.wait(() => binding.challenge.value != null);
        if (cold) {
          final d = rule.document;
          await save(
            streamRuleCompiler
                .compile(
                  StreamRuleDocument(
                    id: d.id,
                    version: d.version,
                    name: d.name,
                    enabled: true,
                    baseUrl: d.baseUrl,
                    payload: {...d.payload, 'userAgent': 'replacement'},
                  ),
                )
                .compiled!,
          );
        }
        final before = h.server.requests.length;
        await binding.openWebViewChallengeWindow();
        final result = await task;
        expect(verified, isTrue);
        expect(h.server.requests, hasLength(before));
        expect(h.backend.openRequests, hasLength(cold ? 1 : 0));
        expect(result.message, contains('重新选择'));
        if (cold) expect(binding.readEnabledRules, isNotNull);
      },
    );
  }
  for (final disabled in [false, true]) {
    test(
      'RT3-05 manual verification rejects ${disabled ? "disabled rule" : "same-version replacement"}',
      () async {
        final f = streamFixtures;
        final rule = f.rule(name: 'manual', host: 'alpha');
        await VelaNetworkSettingsStore.instance.setProxyMode(
          VelaProxyMode.direct,
        );
        const channel = MethodChannel('vela/webview_sniffer');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        addTearDown(() {
          messenger.setMockMethodCallHandler(channel, null);
        });
        final h = await f.start();
        addTearDown(h.close);
        final calls = <String>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call.method);
          if (call.method != 'capturePage' ||
              call.arguments['mode'] != 'manual_verify') {
            return {'errorCode': 'navigation_failed'};
          }
          h.server.playPageOverride = null;
          return {
            'status': 'verified',
            'userAgent': 'fixture-browser',
            'cookies': [
              {
                'name': 'session',
                'value': 'pass',
                'domain': rule.baseUri!.host,
                'path': '/',
                'secure': true,
                'httpOnly': true,
              },
            ],
          };
        });
        h.server.playPageOverride =
            '<form id="challenge-form">Verify you are human</form>';
        final session = h.controller.streamPlaybackSession;
        var latest = rule;
        session.streamSessionBinding.readEnabledRules = () async =>
            disabled ? [] : [latest];
        final task = h.controller.openStreamPlay(
          f.intent(rules: [rule], manualRuleId: rule.document.id),
        );
        await f.wait(
          () =>
              session.streamWebViewChallenge.value != null || calls.isNotEmpty,
        );
        expect(calls, isEmpty);
        expect(h.backend.openRequests, isEmpty);
        final d = rule.document;
        latest = streamRuleCompiler
            .compile(
              StreamRuleDocument(
                id: d.id,
                version: d.version,
                name: d.name,
                enabled: true,
                baseUrl: d.baseUrl,
                payload: {...d.payload, 'userAgent': 'OtherFixture'},
              ),
            )
            .compiled!;
        expect(latest.document.version, d.version);
        expect(latest.document.id, d.id);
        expect(catalogRuleRevision(latest), isNot(catalogRuleRevision(rule)));
        final before = h.server.requests.length;
        await session.openStreamWebViewChallenge();
        final result = await task;
        expect(
          calls,
          ['capturePage'],
          reason:
              'requests=${h.server.requests.length}, opens=${h.backend.openRequests.length}',
        );
        expect(h.server.requests, hasLength(before));
        expect(h.backend.openRequests, isEmpty);
        expect(result.message, contains('重新选择'));
      },
    );
  }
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
  for (final scenario in [
    'RT3-04 RT5-08 back',
    'RT3-04 RT5-08 switch',
    'RT3-04 pending session',
    'RT3-06 route',
    'RT3-06 policy',
    'RT3-07 fallback',
    'RT3-07 fallback dialog',
  ]) {
    testWidgets(scenario, (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final pending = scenario.startsWith('RT3-04');
      final startBackend = scenario.endsWith('route');
      final network = VelaNetworkSettingsStore.instance;
      if (pending) await network.setProxyMode(VelaProxyMode.direct);
      final store = directProbeFixtures.store();
      final rules = StreamRuleBindingController(
        readSnapshot: store.readRuleSnapshot,
        writeSnapshot: store.writeRuleSnapshot,
      );
      await rules.initialize();
      rules.previewImport([
        jsonEncode(
          directProbeFixtures.rule(
            name: 'Rule',
            host: 'alpha',
            webview: !pending && !startBackend,
          ),
        ),
      ]);
      expect(await rules.confirmImport(), isTrue);
      rules.dispose();
      final paths = <String>[];
      final queries = <String?>[];
      var route = 1;
      final client = directProbeFixtures.client((r) async {
        paths.add(r.uri.path);
        final search = r.uri.path.endsWith('/search');
        if (search) queries.add(r.uri.queryParameters['q']);
        final path = startBackend ? '/work/1?route=$route' : '/work/$route';
        final html = search
            ? "<root><li class='hit'><span class='name'>Test Show</span><a href='$path'>go</a></li></root>"
            : "<root><div class='road'><a href='/play/1'>第1集</a></div></root>";
        return StreamRuleHttpResult.success(
          StreamRuleTransportResponse(
            statusCode: 200,
            bodyText: html,
            finalUri: r.uri,
          ),
        );
      });
      final discovery = scenario.startsWith('RT3-07');
      final controller = StreamWorkspaceController();
      if (!discovery) {
        controller.openSubject(
          const BangumiSubjectCandidate(id: 12, name: 'Test Show', nameCn: ''),
        );
      }
      final opened = <StreamPlayIntent>[];
      final metadata = BangumiDiscoveryStore(
        client: HttpBangumiSearchClient(
          client: MockClient(
            (r) async => r.url.path.endsWith('/episodes')
                ? page(1)
                : http.Response(
                    '{"id":12,"type":2,"name":"Test Show","platform":"TV","eps":1}',
                    200,
                  ),
          ),
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StreamWorkspace(
              controller: controller,
              workspaceStore: store,
              sourceProbePool: StreamSourceProbePool(httpClient: client),
              storeFactory: () => metadata,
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
      if (pending) {
        final model = view().model, row = model.allChapters.first;
        unawaited(
          state.handleWorkPlay(
            WorkPlayRequest(
              workId: model.workId,
              seasonKey: model.seasonKeyOfChapter(row.chapterKey),
              chapterKey: row.chapterKey,
              generation: model.generation,
              startPositionMs: 0,
              reason: WorkPlayReason.chapterTap,
              sourceId: row.sources.first.sourceId,
            ),
          ),
        );
        await settle();
        expect(opened, hasLength(1));
        if (scenario.contains('RT5-08')) {
          await tester.runAsync(() async {
            final f = streamFixtures;
            final h = await f.start();
            try {
              final gate = Completer<LogicalEpisodeKey?>();
              final original = opened.single;
              final row = original.chapters.first;
              final intent = StreamPlayIntent(
                detailScope: original.detailScope,
                workId: original.workId,
                selectedEpisode: row.episode,
                chapters: [
                  StreamPlayChapter(
                    episode: row.episode,
                    displayTitle: row.displayTitle,
                    seriesTitle: row.seriesTitle,
                    query: row.query,
                    resolveLocalEpisode: () => gate.future,
                  ),
                ],
                rules: original.rules,
              );
              h.server
                ..searchTitle = 'Test Show'
                ..episodeName = '第1集';
              final task = h.controller.openStreamPlay(intent);
              await f.wait(() => h.leases.issued == 1);
              expect(h.backend.openRequests, isEmpty);
              if (scenario.endsWith('back')) {
                state.backFromWork();
              } else {
                controller.openSubject(const BangumiSubjectCandidate(id: 13, name: 'Other', nameCn: ''));
              }
              final pending = h.controller.streamPlaybackSession.streamSessionBinding.hasPendingOpen;
              gate.complete(null);
              expect((await task).opened, isFalse);
              expect(h.backend.openRequests, isEmpty);
              expect(pending, isFalse);
              await f.wait(() => h.leases.releaseCalls == 1);
              expect(h.leases.released, [1]);
            } finally {
              await h.close();
            }
          });
          await settle();
          await tester.pumpWidget(const SizedBox());
          return;
        }
        await tester.runAsync(() async {
          final h = await streamFixtures.start();
          try {
            final gate = Completer<void>();
            h.server
              ..searchTitle = 'Test Show'
              ..episodeName = '第1集'
              ..gate = gate;
            final task = h.controller.openStreamPlay(opened.single);
            await streamFixtures.wait(() => h.server.requests.isNotEmpty);
            expect(h.backend.openRequests, isEmpty);
            metadata.clearMemoryCache();
            gate.complete();
            final result = await task;
            expect(result.opened, isFalse);
            expect(
              h.backend.openRequests,
              isEmpty,
              reason:
                  'requests=${h.server.requests.length}, leases=${h.leases.issued}',
            );
            expect(h.leases.released, hasLength(h.leases.issued));
          } finally {
            await h.close();
          }
        });
        await settle();
        await tester.pumpWidget(const SizedBox());
        return;
      }
      await settle();
      unawaited(
        discovery
            ? state.searchSources('Test Show')
            : state.openWorkSourceProbeSheet(),
      );
      await settle();
      Future<void> hit(String kind) async {
        await tester.tap(
          find.byWidgetPredicate(
            (w) => w.key.toString().contains('work-source-probe-$kind-'),
          ),
        );
        await settle();
      }

      if (discovery) {
        await hit('item');
        expect(state.activeSubject!.id, 0);
        expect(paths, contains('/work/1'));
        final inDialog = scenario.endsWith('dialog');
        if (inDialog) {
          unawaited(state.openWorkSourceProbeSheet());
          await settle();
        }
        paths.clear();
        route = 2;
        if (inDialog) {
          await tester.tap(find.byKey(const ValueKey('probe-route-toggle')));
        } else {
          await network.update(
            network.value.copyWith(
              streamSourceRoutes: {
                state.fallbackSelection!.ruleId:
                    StreamSourceNetworkRoute.direct,
              },
            ),
          );
        }
        await settle();
        expect(paths.where((path) => !path.endsWith('/search')), isEmpty);
        expect(state.fallbackSelection, isNull);
        expect(view().model.allChapters, isEmpty);
        if (!inDialog) {
          expect(paths, isEmpty);
          unawaited(state.openWorkSourceProbeSheet());
          await settle();
        }
        expect(paths, hasLength(1));
        await hit('play');
        expect(paths, contains('/work/2'));
        expect(paths, isNot(contains('/work/1')));
        expect(opened.single.manualWorkItem!.url!.path, '/work/2');
      } else if (scenario.endsWith('policy')) {
        await network.setBangumiBaseUrl(root);
        await settle();
        expect(find.byType(WorkSourceProbeSheet), findsNothing);
      } else {
        final input = find.byKey(
          const ValueKey('work-source-probe-search-input'),
        );
        await tester.enterText(input, 'Test Show custom');
        await tester.testTextInput.receiveAction(TextInputAction.search);
        await settle();
        final generation = state.workGeneration, attempt = state.playAttempt;
        paths.clear();
        route = 2;
        await tester.tap(find.byKey(const ValueKey('probe-route-toggle')));
        await settle();
        expect(
          tester.widget<TextField>(input).controller!.text,
          'Test Show custom',
        );
        expect(paths, hasLength(1));
        expect(paths.single, endsWith('/search'));
        expect(queries.last, 'Test Show custom');
        final after = (state.workGeneration, state.playAttempt);
        await hit('play');
        expect(opened, hasLength(1));
        expect(
          opened.single.manualWorkItem!.url!.queryParameters['route'],
          '2',
        );
        expect(after, (generation, attempt));
        await tester.runAsync(() async {
          final h = await streamFixtures.start();
          try {
            h.server
              ..searchTitle = 'Test Show'
              ..episodeName = '第1集';
            final result = await streamFixtures.open(h, opened.single);
            expect(result.opened, isTrue);
            expect(h.backend.openRequests, hasLength(1));
          } finally {
            await h.close();
          }
        });
      }
      await tester.pumpWidget(const SizedBox());
    });
  }
}
