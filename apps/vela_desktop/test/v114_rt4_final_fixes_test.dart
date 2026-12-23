import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_play/probe_coordinator.dart'
    show catalogRuleRevision;
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/media/bangumi_discovery_cache.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart'
    show StreamRuleRoute;
import 'package:vela_desktop/src/media/stream_repository_index.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/stream_source_probe_pool.dart';
import 'package:vela_desktop/src/quality/network_settings.dart';
import 'package:vela_desktop/src/ui/workspace/stream_repository_view.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/navigation.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';
import 'package:vela_desktop/src/ui/workspace/work_source_probe_sheet.dart';

import 'stream_session_binding_test.dart' show streamFixtures;
import 'v114_rt1b_redteam_fixes_test.dart' show temp, ep, page, root;
import 'v114_stream_direct_episode_play_test.dart' show directProbeFixtures;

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
