import 'dart:async';
import 'dart:convert';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/media/bangumi_discovery_cache.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart' show StreamRuleRoute;
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/stream_source_probe_pool.dart';
import 'package:vela_desktop/src/quality/network_settings.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/navigation.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';
import 'package:vela_desktop/src/ui/workspace/work_source_probe_sheet.dart';

import '../../stream_session_binding_test.dart' show streamFixtures;
import '../catalog_metadata/fixtures/episode_catalog.dart' show page, root, temp;
import '../playback_orchestrator/fixtures/direct_probe.dart' show directProbeFixtures;

void main() {
  group('workspace cache switch and manual verification', () {
    setUp(() {
      final old = VelaNetworkSettingsStore.instance;
      addTearDown(() => VelaNetworkSettingsStore.instance = old);
      VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
        persistToDisk: false,
      );
    });
    for (final scenario in [
      'RT2-08 switch',
      'RT2-08 clear',
      'RT2-08 disk',
      'RT2-09 localOnly retry',
      'RT2-10 manual verification',
    ]) {
      testWidgets(scenario, (tester) async {
        final network = VelaNetworkSettingsStore.instance;
        if (scenario.endsWith('disk')) {
          final old = BangumiDiscoveryCache.instance;
          BangumiDiscoveryCache.instance = BangumiDiscoveryCache(
            directory: temp(),
          );
          addTearDown(() => BangumiDiscoveryCache.instance = old);
        }
        await network.setProxyMode(VelaProxyMode.direct);
        final db = directProbeFixtures.store();
        final rules = StreamRuleBindingController(
          readSnapshot: db.readRuleSnapshot,
          writeSnapshot: db.writeRuleSnapshot,
        );
        await rules.initialize();
        rules.previewImport([
          jsonEncode(
            directProbeFixtures.rule(name: 'Rule', host: 'alpha', webview: true),
          ),
        ]);
        expect(await rules.confirmImport(), isTrue);
        rules.dispose();
        final first = Completer<http.Response>();
        var catalogs = 0, probes = 0, plays = 0;
        final store = BangumiDiscoveryStore(
          client: HttpBangumiSearchClient(
            client: MockClient((r) async {
              if (r.url.path.endsWith('/episodes')) {
                return ++catalogs == 1 ? first.future : page(2);
              }
              return http.Response(
                '{"id":12,"type":2,"name":"Test Show","platform":"TV","eps":3}',
                200,
              );
            }),
          ),
        );
        Future<StreamSessionResult?> play(StreamPlayIntent intent) async {
          plays++;
          return const StreamSessionResult(
            outcome: StreamSessionOutcome.failed,
            message: '需要验证',
          );
        }

        final controller = StreamWorkspaceController()
          ..openSubject(
            const BangumiSubjectCandidate(id: 12, name: 'Test Show', nameCn: ''),
          );
        await tester.binding.setSurfaceSize(const Size(1200, 900));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: StreamWorkspace(
                controller: controller,
                workspaceStore: db,
                storeFactory: () => store,
                sourceProbePool: StreamSourceProbePool(
                  httpClient: directProbeFixtures.client((r) async {
                    probes++;
                    throw StateError('unexpected probe');
                  }),
                ),
                onPlayIntent: play,
              ),
            ),
          ),
        );
        Future<void> settle() async {
          for (var i = 0; i < 8; i++) {
            await tester.pump(const Duration(milliseconds: 60));
          }
        }

        await settle();
        final state = tester.state<StreamNavigationState>(
          find.byType(StreamWorkspace),
        );
        WorkDetailView view() =>
            tester.widget<WorkDetailView>(find.byType(WorkDetailView));
        WorkPlayRequest request() {
          final m = view().model, row = m.allChapters.first;
          return WorkPlayRequest(
            workId: m.workId,
            seasonKey: m.seasonKeyOfChapter(row.chapterKey),
            chapterKey: row.chapterKey,
            generation: m.generation,
            startPositionMs: 0,
            reason: WorkPlayReason.chapterTap,
            sourceId: scenario.startsWith('RT2-10')
                ? null
                : row.sources.first.sourceId,
          );
        }

        final original = view().model;
        expect(original.allChapters, hasLength(3));
        if (scenario.startsWith('RT2-08')) {
          final stale = request();
          if (scenario.endsWith('switch')) {
            await network.setBangumiBaseUrl(root);
          } else if (scenario.endsWith('disk')) {
            bool? cleared;
            unawaited(
              BangumiDiscoveryCache.instance.clear().then((ok) {
                cleared = ok;
              }),
            );
            expect(state.workModel!.allChapters, isEmpty);
            for (var i = 0; i < 80 && cleared == null; i++) {
              await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 10)),
              );
              await tester.pump();
            }
            expect(cleared, isTrue);
          } else {
            store.clearMemoryCache();
          }
          expect(state.workGeneration, greaterThan(original.generation));
          await state.handleWorkPlay(stale);
          first.complete(page(1));
          await settle();
          expect(plays, 0);
          expect(view().model.generation, greaterThan(original.generation));
          expect(view().model.allChapters.single.episodeNumber, 2);
        } else if (scenario.startsWith('RT2-09')) {
          view().onSourceModeChanged!(WorkSourceMode.localOnly);
          state.cancelWorkLoading();
          await settle();
          expect(view().model.sourceMode, WorkSourceMode.localOnly);
          state.retryWorkLoading();
          final retryMode = state.workModel!.sourceMode;
          first.complete(page(1));
          await settle();
          expect(retryMode, WorkSourceMode.localOnly);
          expect(view().model.allChapters.single.episodeNumber, 2);
          expect(view().model.sourceMode, WorkSourceMode.localOnly);
          await state.openWorkSourceProbeSheet();
          expect(probes, 0);
        } else {
          first.complete(page(1));
          await settle();
          final gate = Completer<void>();
          const channel = MethodChannel('vela/webview_sniffer');
          final messenger = tester.binding.defaultBinaryMessenger;
          var verifying = false;
          messenger.setMockMethodCallHandler(channel, (call) async {
            if (call.method != 'capturePage') return null;
            verifying = true;
            await gate.future;
            return {
              'status': 'verified',
              'userAgent': 'agent',
              'cookies': [
                {
                  'name': 'a',
                  'value': 'v',
                  'domain': 'alpha.example.test',
                  'path': '/',
                  'secure': true,
                  'httpOnly': true,
                },
              ],
            };
          });
          addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
          final id = StreamRuleBindingSnapshot.parseSnapshot(db.ruleSnapshot)
              .enabledSources
              .single
              .ruleId;
          StreamRuleRoute.restricted[id] = 'manual_verification_required';
          addTearDown(StreamRuleRoute.clear);
          await state.handleWorkPlay(request());
          expect(plays, 1);
          state.failedVerification!.open();
          await settle();
          await tester.tap(
            find.descendant(
              of: find.byType(SimpleDialog),
              matching: find.text('Rule'),
            ),
          );
          await settle();
          expect(verifying, isTrue);
          final before = db.ruleSnapshot!;
          final changed =
              jsonDecode(before.replaceAll('VelaFixture', 'OtherFixture')) as Map;
          (changed['rules'][0]['document'] as Map).remove('version');
          final after = jsonEncode(changed);
          expect(after, isNot(before));
          final old = StreamRuleBindingSnapshot.parseSnapshot(before)
              .enabledSources
              .single;
          final next = StreamRuleBindingSnapshot.parseSnapshot(after)
              .enabledSources
              .single;
          expect(next.ruleId, old.ruleId);
          expect(next.version, isNot(old.version));
          db.ruleSnapshot = after;
          gate.complete();
          await settle();
          expect(plays, 1);
          expect(state.notice, contains('重新选择'));
        }
        await tester.pumpWidget(const SizedBox());
      });
    }
  });

  group('workspace route changes and pending sessions', () {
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
  });
}
