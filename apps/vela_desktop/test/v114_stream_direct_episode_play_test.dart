import 'dart:async';
import 'dart:convert';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/stream_source_probe_pool.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/navigation.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';
import 'package:vela_desktop/src/ui/workspace/work_source_probe_sheet.dart';

final class _MemoryWorkspaceStore implements StreamWorkspaceStore {
  final Map<String, StreamFavorite> favorites = <String, StreamFavorite>{};
  String? ruleSnapshot;

  @override
  Future<List<StreamFavorite>> listFavorites({int limit = 500}) async =>
      favorites.values.take(limit).toList(growable: false);

  @override
  Future<void> addFavorite({
    required String workId,
    required String label,
    required Map<String, Object?> payload,
  }) async {
    final now = DateTime.now().toUtc();
    final existing = favorites[workId];
    favorites[workId] = StreamFavorite(
      favoriteId: existing?.favoriteId ?? 'fav_${workId.replaceAll(':', '_')}',
      workId: workId,
      label: label,
      payload: payload,
      createdAt: existing?.createdAt ?? now,
      updatedAt: now,
    );
  }

  @override
  Future<void> removeFavorite(String workId) async {
    favorites.remove(workId);
  }

  @override
  Future<String?> readRuleSnapshot() async => ruleSnapshot;

  @override
  Future<bool> writeRuleSnapshot(String rawJson) async {
    ruleSnapshot = rawJson;
    return true;
  }
}

final class _MockProbeClient implements StreamRuleHttpClient {
  _MockProbeClient(this._handler);

  final Future<StreamRuleHttpResult> Function(StreamRuleTransportRequest) _handler;
  int callCount = 0;

  @override
  Future<StreamRuleHttpResult> send(
    StreamRuleTransportRequest request, {
    required StreamRequestCancellation cancellation,
  }) {
    callCount++;
    return _handler(request);
  }
}

Map<String, Object?> _rulePayload({required String name, required String host, bool webview = false}) =>
    <String, Object?>{
      ...webview ? <String, Object?>{'useWebview': true} : const <String, Object?>{},
      'name': name,
      'version': '7',
      'enabled': true,
      'baseUrl': 'https://$host.example.test',
      'searchMode': 'xpath',
      'searchURL': '/r1/search?q=@keyword',
      'searchList': "//li[@class='hit']",
      'searchName': ".//span[@class='name']/text()",
      'searchResult': './/a/@href',
      'chapterMode': 'xpath',
      'chapterRoads': "//div[@class='road']",
      'chapterResult': './a',
      'userAgent': 'VelaFixture/1.0',
    };

void main() {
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
          return http.Response('{"total":1,"data":[{"id":10,"name":"Old","type":0,"sort":1}]}', 200);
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
            workspaceStore: _MemoryWorkspaceStore(),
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
    next.complete(http.Response('{"total":1,"data":[{"id":20,"name":"New","type":0,"sort":1}]}', 200));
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
      final store = _MemoryWorkspaceStore();
      final rules = StreamRuleBindingController(
        readSnapshot: store.readRuleSnapshot,
        writeSnapshot: store.writeRuleSnapshot,
      );
      await rules.initialize();
      rules.previewImport([jsonEncode(_rulePayload(name: 'Rule', host: 'alpha', webview: true))]);
      expect(await rules.confirmImport(), isTrue);
      rules.dispose();
      final path = <String>[];
      final firstResponse = Completer<void>();
      final client = _MockProbeClient((r) async {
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
}

// Share the same in-memory workspace and probe transport with RT-13–15.
final directProbeFixtures = (
  store: _MemoryWorkspaceStore.new,
  client: _MockProbeClient.new,
  rule: _rulePayload,
);
