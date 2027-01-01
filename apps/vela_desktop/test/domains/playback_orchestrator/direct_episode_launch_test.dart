import 'dart:async';
import 'dart:convert';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_directory_discovery.dart' show streamRuleWorkId;
import 'package:vela_desktop/src/app/stream_discovery/playback_session_runtime.dart';
import 'package:vela_desktop/src/app/stream_partition_binding.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/stream_source_probe_pool.dart';
import 'package:vela_desktop/src/quality/network_settings.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_resume_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/navigation.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';
import 'package:vela_desktop/src/ui/workspace/work_source_probe_sheet.dart';

import '../../stream_session_binding_test.dart' show streamFixtures;
import '../catalog_metadata/fixtures/episode_catalog.dart' show ep, page, temp;
import 'fixtures/direct_probe.dart' show directProbeFixtures;

void main() {
  group('direct episode play', () {
    testWidgets('B7 phase only schedules periodic work while visible', (tester) async {
      final timers = <Timer>[];
      final model = WorkDetailViewModel(workId: 'bangumi:12', title: 'Show');
      final phase = StreamPlayPhaseState(
        workId: model.workId,
        chapterKey: 'ep1',
        phase: StreamPlayPhase.openingStream,
        startedAt: DateTime.now().subtract(const Duration(seconds: 9)),
      );
      final key = GlobalKey<WorkDetailViewState>();
      Widget page(bool enabled) => MaterialApp(
        home: TickerMode(
          enabled: enabled,
          child: WorkDetailView(key: key, model: model, playPhase: phase),
        ),
      );
      await runZoned(
        () async {
          await tester.pumpWidget(page(true));
          expect(timers.where((t) => t.isActive), hasLength(1));
          await tester.pumpWidget(page(false));
          expect(timers.where((t) => t.isActive), isEmpty);
          await tester.pumpWidget(page(true));
          expect(timers.where((t) => t.isActive), hasLength(1));
          await tester.pumpWidget(const SizedBox());
          expect(timers.where((t) => t.isActive), isEmpty);
        },
        zoneSpecification: ZoneSpecification(
          createPeriodicTimer: (self, parent, zone, period, callback) {
            final timer = parent.createPeriodicTimer(zone, period, callback);
            if (period == const Duration(seconds: 1)) timers.add(timer);
            return timer;
          },
        ),
      );
    });

    testWidgets('B6-C02/C03 stale directory renders before pending detail and refresh', (tester) async {
      final now = DateTime.utc(2026);
      var calls = 0;
      final detail = Completer<http.Response>();
      final next = Completer<http.Response>();
      final store = BangumiDiscoveryStore(
        clock: () => now,
        client: HttpBangumiSearchClient(
          client: MockClient((r) async {
            if (r.url.path.endsWith('/subjects/12')) return detail.future;
            if (!r.url.path.endsWith('/episodes')) return http.Response('', 404);
            if (++calls == 2) return next.future;
            return http.Response('{"total":1,"data":[{"id":10,"subjectID":12,"name":"Old","type":0,"sort":1}]}', 200);
          }),
        ),
      );
      await store.refreshEpisodeCatalog(12);
      final controller = StreamWorkspaceController()
        ..openSubject(const BangumiSubjectCandidate(id: 12, name: 'Show', nameCn: ''));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StreamWorkspace(
              controller: controller,
              clock: () => now.add(const Duration(hours: 7)),
              workspaceStore: directProbeFixtures.store(),
              storeFactory: () => store,
            ),
          ),
        ),
      );
      await tester.pump();
      String? key() => tester.widget<WorkDetailView>(find.byType(WorkDetailView)).model.selectedChapterKey;
      expect(key(), 'bangumi:12:ep:10');
      expect(calls, 2);
      detail.complete(http.Response('', 404));
      await tester.pump();
      expect(key(), 'bangumi:12:ep:10');
      next.complete(http.Response('{"total":1,"data":[{"id":20,"subjectID":12,"name":"New","type":0,"sort":1}]}', 200));
      await tester.pump();
      await tester.pump();
      expect(key(), 'bangumi:12:ep:20');
      expect(calls, 2);
    });

    for (final scenario in [
      '第7集',
      'SP 1',
      'OVA',
      '预告',
      'missing',
      'skeleton',
      'standalone',
      'lastTap',
      'newSubject',
    ]) {
      final race = scenario == 'lastTap' || scenario == 'newSubject';
      final standalone = scenario == 'standalone';
      final skeleton = scenario == 'missing' || scenario == 'skeleton';
      final episode = scenario == 'missing'
          ? '第1集'
          : skeleton || standalone || race
          ? '第7集'
          : scenario;
      testWidgets('B7-R03 direct locked item $scenario without catalog', (tester) async {
        await tester.binding.setSurfaceSize(const Size(1200, 900));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final store = directProbeFixtures.store();
        final rules = StreamRuleBindingController(
          readSnapshot: store.readRuleSnapshot,
          writeSnapshot: store.writeRuleSnapshot,
        );
        await rules.initialize();
        rules.previewImport([jsonEncode(directProbeFixtures.rule(name: 'Rule', host: 'alpha', webview: true))]);
        expect(await rules.confirmImport(), isTrue);
        rules.dispose();
        final path = <String>[];
        final firstResponse = Completer<void>();
        final client = directProbeFixtures.client((r) async {
          path.add(r.uri.path);
          if (race && r.uri.path == '/work/2') await firstResponse.future;
          final html = r.uri.path.endsWith('/search')
              ? "<root><li class='hit'><span class='name'>Test Show</span><a href='/work/2'>go</a></li></root>"
              : "<root><div class='road'><a href='/play/7'>$episode</a></div></root>";
          return StreamRuleHttpResult.success(
            StreamRuleTransportResponse(statusCode: 200, bodyText: html, finalUri: r.uri),
          );
        });
        final controller = StreamWorkspaceController();
        if (!standalone) {
          controller.openSubject(const BangumiSubjectCandidate(id: 12, name: 'Test Show', nameCn: ''));
        }
        final opened = <StreamPlayIntent>[];
        final late = Completer<http.Response>();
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
                          : skeleton && r.url.path.endsWith('/subjects/12')
                          ? http.Response('{"id":12,"type":2,"name":"Test Show","platform":"TV","eps":12}', 200)
                          : http.Response('', 404),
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
        final state = tester.state<StreamNavigationState>(find.byType(StreamWorkspace));
        if (standalone) {
          unawaited(state.searchSources('Test Show'));
          await settle();
        } else {
          if (skeleton) {
            final model = tester.widget<WorkDetailView>(find.byType(WorkDetailView)).model;
            expect(model.allChapters, hasLength(12));
            expect(model.allChapters.first.catalogComplete, isFalse);
            expect(tester.state<WorkDetailViewState>(find.byType(WorkDetailView)).canContinue, isTrue);
            tester
                .state<WorkDetailViewState>(find.byType(WorkDetailView))
                .tapChapter(model.allChapters.elementAt(6));
            await settle();
            expect(state.selectedWorkChapterKey, endsWith(':main:7'));
          }
          final button = find.byKey(const ValueKey('work-detail-open-source-probe'));
          await tester.ensureVisible(button);
          await tester.tap(button);
          await settle();
        }
        final play = find.byWidgetPredicate((w) => w.key.toString().contains('work-source-probe-play-'));
        expect(play, findsOneWidget, reason: path.toString());
        final sheet = tester.widget<WorkSourceProbeSheet>(find.byType(WorkSourceProbeSheet));
        await tester.tap(play);
        await settle();
        expect(path, contains('/work/2'));
        if (race) {
          expect(opened, isEmpty);
          if (scenario == 'lastTap') {
            final rule = sheet.rules.single;
            sheet.onPlayItem(
              WorkSourceProbePlaySelection(
                ruleId: rule.document.id,
                ruleName: 'Rule',
                keyword: 'Test Show',
                workIndex: 1,
                item: StreamRuleSearchItem(name: 'Test Show', url: rule.baseUri!.resolve('/work/3')),
              ),
            );
            await settle();
            expect(opened.single.manualWorkIndex, 1);
            expect(opened.single.manualWorkItem?.url?.path, '/work/3');
          } else {
            controller.openSubject(const BangumiSubjectCandidate(id: 13, name: 'Another', nameCn: ''));
            await settle();
            expect(state.workGeneration, greaterThan(1));
            expect(state.selectedWorkChapterKey, isNull);
          }
          firstResponse.complete();
          late.complete(http.Response('{"total":0,"data":[]}', 200));
          await settle();
          expect(opened, hasLength(scenario == 'lastTap' ? 1 : 0));
          return;
        }
        if (standalone) {
          final intent = opened.single;
          expect(intent.workId, matches(r'^stream:v1:[0-9a-f]{24}$'));
          expect(intent.selectedEpisode.episodeKey, startsWith('provisional:v1:w'));
          expect(intent.selectedEpisode.episodeKey, endsWith(':main:7'));
          expect(intent.manualWorkItem?.name, 'Test Show');
          return;
        }
        if (scenario == 'missing') expect(state.notice, contains('07'));
        if (episode == '第7集') {
          final intent = opened.single;
          expect(intent.manualWorkIndex, 0);
          expect(intent.manualWorkItem?.name, 'Test Show');
          expect(intent.selectedEpisode.episodeKey, 'provisional:v1:b12:su:main:7');
          expect(intent.chapters.single.seriesTitle, 'Test Show');
          expect(intent.chapters.single.episodeNumber, 7);
        } else {
          expect(opened, isEmpty);
        }
        late.complete(
          http.Response(
            jsonEncode({
              'total': skeleton ? 12 : 2,
              'data': [
                if (skeleton)
                  for (var n = 1; n <= 12; n++) {'id': n * 10, 'name': 'Real $n', 'type': 0, 'sort': n}
                else ...[
                  {'id': 10, 'name': 'One', 'type': 0, 'sort': 1},
                  {'id': 70, 'name': 'Seven', 'type': 0, 'sort': 7},
                ],
              ],
            }),
            200,
          ),
        );
        await settle();
        expect(opened.length, episode == '第7集' ? 1 : 0);
        final real = tester.widget<WorkDetailView>(find.byType(WorkDetailView)).model;
        expect(real.allChapters.where((c) => c.episodeNumber == 7).single.chapterKey, 'bangumi:12:ep:70');
        expect(real.allChapters, hasLength(skeleton ? 12 : 2));
        expect(real.allChapters.every((c) => c.chapterKey.startsWith('bangumi:12:ep:')), isTrue);
        expect(real.failureMessage, isNull);
        if (episode == '第7集' || skeleton) {
          expect(real.selectedChapterKey, 'bangumi:12:ep:70');
        }
      });
    }

    test('B7 offline direct_episode_play', () async {
      for (final n in [0, 12, 100000000]) {
        final model = await loadStreamWorkDetail(
          store: BangumiDiscoveryStore(
            client: HttpBangumiSearchClient(client: MockClient((_) async => http.Response('', 503))),
          ),
          subject: const BangumiSubjectCandidate(id: 12, nameCn: '', name: 'Show S2'),
          subjectDetail: BangumiSubjectDetail(subjectId: 12, name: 'Show S2', eps: n, platform: 'TV'),
        );
        expect(model.allChapters.length, n == 12 ? 12 : 0);
        if (n == 12) {
          expect(model.allChapters.first.catalogComplete, isFalse);
          expect(model.allChapters.last.title, '第 12 集');
        }
      }
    });
  });

  group('direct episode launch edge cases', () {
    setUp(() {
      final old = VelaNetworkSettingsStore.instance;
      addTearDown(() => VelaNetworkSettingsStore.instance = old);
      VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
        persistToDisk: false,
      );
    });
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
      'choice with no output',
      'choice with output',
      'choice with late output',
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
        if (scenario == 'RT-15 rule' || scenario.startsWith('choice ')) {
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
          if (scenario.startsWith('choice ')) {
            final sheet = tester.widget<WorkSourceProbeSheet>(find.byType(WorkSourceProbeSheet));
            final rule = sheet.rules.single;
            final url = rule.baseUri!.resolve('/work/manual');
            const word = 'only-this-rule';
            final pick = WorkSourceProbePlaySelection(
              ruleId: rule.document.id, ruleName: rule.document.name, keyword: word,
              workIndex: 0, item: StreamRuleSearchItem(name: 'Test Show', url: url),
            );
            Navigator.of(tester.element(find.byType(WorkSourceProbeSheet))).pop();
            await settle();
            sheet.onPlayItem(pick);
            wait.complete();
            await settle();
            final intent = opened.single;
            expect(intent.manualWorkKeyword, word);
            final row = view().model.allChapters.firstWhere((c) => c.episodeNumber == 7);
            Future<void> repeat() async {
              unawaited(state.handleWorkPlay(WorkPlayRequest(
                workId: view().model.workId, seasonKey: view().model.seasonKeyOfChapter(row.chapterKey),
                chapterKey: row.chapterKey, generation: view().model.generation, startPositionMs: 0,
                reason: WorkPlayReason.chapterTap,
                sourceId: encodeStreamRuleSourceId(rule.document.id, rule.document.version),
              )));
              await settle();
            }
            Future<void> verify() async {
              await intent.onVerifiedPlayback!(rule.document.id, rule.document.version, url);
              await settle();
            }
            final verified = scenario == 'choice with output';
            if (verified) await verify();
            await repeat();
            expect(opened, hasLength(2));
            expect(opened.last.manualWorkKeyword, verified ? word : null);
            if (scenario == 'choice with late output') {
              await verify();
              await repeat();
              expect(opened, hasLength(3));
              expect(opened.last.manualWorkKeyword, isNull);
            }
            if (verified) {
              state.invalidateRuleRoute();
              unawaited(state.openWorkSourceProbeSheet());
              await settle();
              final next = tester.widget<WorkSourceProbeSheet>(find.byType(WorkSourceProbeSheet));
              expect(next.keywords, isNot(contains(word)));
            }
            await tester.pumpWidget(const SizedBox());
            return;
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
  });
}
