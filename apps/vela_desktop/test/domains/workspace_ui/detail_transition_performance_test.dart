import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_play/management_index.dart' show StreamSourceCollectionSnapshot;
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/bangumi_series_graph.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart' show StreamFavorite;
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/motion/vela_matched_poster_flight.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_view.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_source_snapshot_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/detail_transition_gate.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/navigation.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/session.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';

import '../../stream_f1_v112_test.dart' show source;
import '../catalog_metadata/fixtures/series_graph_response.dart' show reply, root;

class _FakeRuleStore extends Fake implements StreamWorkspaceStore {
  _FakeRuleStore(this.snapshot);
  final String snapshot;
  int readCount = 0;

  @override
  Future<String?> readRuleSnapshot() async {
    readCount++;
    return snapshot;
  }

  @override
  Future<List<StreamFavorite>> listFavorites({int limit = 500}) async => const [];
}

class _DeferredClient extends HttpBangumiSearchClient {
  _DeferredClient()
    : super(
        client: MockClient((r) async {
          if (r.url.path == '/v0/episodes') {
            return reply({
              'total': 1,
              'data': [
                {'id': 801, 'type': 0, 'sort': 1, 'name': 'Episode 1'},
              ],
            });
          }
          if (r.url.path == '/v0/subjects/1') {
            return reply({
              'id': 1,
              'name': 'Alpha',
              'name_cn': '阿尔法',
              'type': 2,
              'eps': 1,
              'platform': 'TV',
            });
          }
          return reply({'data': <Object>[], 'total': 0});
        }),
      );

  bool graphStarted = false;
  final graphCompleter = Completer<BangumiSeriesGraph?>();
  final stillsCompleter = Completer<Map<int, String>>();

  @override
  Future<BangumiSeriesGraph?> fetchSeriesGraph(
    BangumiSubjectCandidate root, {
    bool bypassCache = false,
    Future<void>? abortTrigger,
  }) {
    graphStarted = true;
    return graphCompleter.future;
  }

  @override
  Future<Map<int, String>> fetchEpisodeStills(
    int subjectId, {
    String? name,
    String? nameCn,
    List<String> aliases = const [],
    int? year,
    int? episodeCount,
    String? format,
    Map<int, DateTime?> airDates = const {},
    bool catalogComplete = false,
    int? seasonNumber,
    Future<void>? abortTrigger,
  }) => stillsCompleter.future;
}

Widget _wrap({
  required Widget child,
  required VelaPosterFlightController flight,
  bool reduceMotion = false,
}) => MaterialApp(
  home: VelaAppearanceScope(
    tokens: VelaVisualTokens.fromPreferences(
      AppearancePreferences(
        qualityTier: VisualQualityTier.cinema,
        surfaceTheme: VelaSurfaceTheme.chromaticLight,
        reduceMotion: reduceMotion,
      ),
    ),
    child: Scaffold(
      body: VelaPosterFlightScope(
        controller: flight,
        child: Stack(
          children: [
            const Positioned(
              left: 20,
              top: 20,
              width: 120,
              height: 180,
              child: SizedBox(key: ValueKey('flight-origin-card')),
            ),
            Positioned.fill(child: child),
          ],
        ),
      ),
    ),
  ),
);

String _sampleSnapshotJson() {
  final rule = source('alpha', web: true);
  final binding = StreamRuleBindingSnapshot(
    autoSelectSource: true,
    rules: [StreamRuleStoredRule(document: rule.document, enabled: true, compiled: rule)],
  );
  return StreamSourceSnapshotCodec.encode(
    StreamSourceSnapshotAggregate(
      ruleBinding: binding,
      collection: StreamSourceCollectionSnapshot.empty(),
      workPreferences: const {'workPreferredRule:bangumi:1': 'alpha'},
    ),
  );
}

void main() {
  testWidgets(
    'warm RuleSnapshotCache serves identical top and aggregate instances',
    (tester) async {
      final raw = _sampleSnapshotJson();
      final flight = VelaPosterFlightController();
      addTearDown(flight.dispose);
      final client = _DeferredClient();

      await tester.pumpWidget(
        _wrap(
          flight: flight,
          reduceMotion: true,
          child: StreamWorkspace(
            workspaceStore: _FakeRuleStore(raw),
            storeFactory: () => BangumiDiscoveryStore(client: client),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      final state = tester.state<StreamSessionState>(find.byType(StreamWorkspace));
      final loaded = await state.readRuleSnapshotString();
      expect(loaded, raw);

      final top1 = state.cachedRuleSnapshot(loaded);
      final top2 = state.cachedRuleSnapshot(loaded);
      final agg1 = state.cachedRuleAggregate(loaded);
      final agg2 = state.cachedRuleAggregate(loaded);

      expect(identical(top1, top2), isTrue);
      expect(identical(agg1, agg2), isTrue);
      expect(top1.rules, hasLength(1));
      expect(agg1.workPreferences['workPreferredRule:bangumi:1'], 'alpha');
      expect(state.cachedRuleSnapshot(null).rules, isEmpty);
      expect(state.cachedRuleAggregate(null).workPreferences, isEmpty);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'WorkDetailView does not subscribe to VelaPosterFlightScope notifications',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final flight = VelaPosterFlightController();
      addTearDown(flight.dispose);

      await tester.pumpWidget(
        _wrap(
          flight: flight,
          child: WorkDetailView(
            model: WorkDetailViewModel(workId: 'bangumi:99', title: 'No Rebuild'),
          ),
        ),
      );
      await tester.pump();

      final detailElement = tester.element(find.byType(WorkDetailView));
      final originContext = tester.element(find.byKey(const ValueKey('flight-origin-card')));

      expect(detailElement.dirty, isFalse);
      flight.captureSource(workKey: 'bangumi:99', sourceContext: originContext);
      expect(flight.isTransitioning, isTrue);
      expect(detailElement.dirty, isFalse);

      await tester.pump();
      expect(detailElement.dirty, isFalse);

      flight.cancelActiveFlight();
      expect(flight.isTransitioning, isFalse);
      expect(detailElement.dirty, isFalse);

      await tester.pump();
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'pendingSubject skips hidden StreamDiscoveryView on Frame 1 and mounts on back',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final flight = VelaPosterFlightController();
      addTearDown(flight.dispose);
      final client = _DeferredClient();
      final controller = StreamWorkspaceController()..openSubject(root);

      await tester.pumpWidget(
        _wrap(
          flight: flight,
          reduceMotion: true,
          child: StreamWorkspace(
            controller: controller,
            storeFactory: () => BangumiDiscoveryStore(client: client),
          ),
        ),
      );
      await tester.pump();

      final state = tester.state<StreamNavigationState>(find.byType(StreamWorkspace));
      expect(state.pane, StreamPane.work);
      expect(state.discoveryBuilt, isFalse);
      expect(find.byType(StreamDiscoveryView), findsNothing);
      expect(find.byType(WorkDetailView), findsOneWidget);

      state.backFromWork();
      await tester.pump();

      expect(state.pane, StreamPane.discovery);
      expect(state.discoveryBuilt, isTrue);
      expect(find.byType(StreamDiscoveryView), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'mid-flight workModel updates batch until flight settles and defer auto graph',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final flight = VelaPosterFlightController();
      addTearDown(flight.dispose);
      final client = _DeferredClient();
      final raw = _sampleSnapshotJson();
      final store = _FakeRuleStore(raw);
      final wsController = StreamWorkspaceController();

      await tester.pumpWidget(
        _wrap(
          flight: flight,
          child: StreamWorkspace(
            controller: wsController,
            workspaceStore: store,
            storeFactory: () => BangumiDiscoveryStore(client: client),
          ),
        ),
      );
      await tester.pump();

      final originContext = tester.element(find.byKey(const ValueKey('flight-origin-card')));
      final state = tester.state<StreamNavigationState>(find.byType(StreamWorkspace));
      await state.readRuleSnapshotString();

      flight.captureSource(workKey: 'bangumi:1', sourceContext: originContext);
      expect(flight.isTransitioning, isTrue);

      wsController.openSubject(root);
      await tester.pump();

      final initialModel = state.workModel!;
      expect(initialModel.isLoading, isTrue);

      client.stillsCompleter.complete({801: 'https://example.invalid/ep1.jpg'});
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }

      expect(flight.isTransitioning, isTrue);
      expect(identical(state.workModel, initialModel), isTrue);
      expect(state.workModel!.allChapters, isEmpty);
      expect(state.workModel!.subjectDetail, isNull);
      expect(client.graphStarted, isFalse);

      flight.cancelActiveFlight();
      await tester.pump();

      expect(state.workModel!.isLoading, isFalse);
      expect(state.workModel!.subjectDetail?.subjectId, 1);
      expect(state.workModel!.allChapters, hasLength(1));
      expect(state.workAbort, isNull);
      expect(client.graphStarted, isTrue);
      expect(state.workModel!.relatedLoading, isFalse);

      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'DetailTransitionGate discards stale buffered updates when cancelled mid-flight',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final flight = VelaPosterFlightController();
      addTearDown(flight.dispose);
      final gate = DetailTransitionGate();
      addTearDown(gate.dispose);

      await tester.pumpWidget(_wrap(flight: flight, child: const SizedBox.shrink()));
      final originContext = tester.element(find.byKey(const ValueKey('flight-origin-card')));
      flight.captureSource(workKey: 'bangumi:7', sourceContext: originContext);

      var committed = 0;
      var settledActionRan = false;
      final base = WorkDetailViewModel(workId: 'bangumi:7', title: 'Initial', isLoading: true);
      gate.beginGeneration(1, flight, canFlush: (_) => true, commit: (_) => committed++);
      gate.submit(
        generation: 1,
        liveModel: base,
        canFlush: (_) => true,
        commit: (_) => committed++,
        transformModel: (m) => WorkDetailViewModel(workId: m.workId, title: 'Updated'),
        enabledOnlineSourceCount: 3,
      );
      gate.runWhenSettled(1, canRun: () => true, action: () => settledActionRan = true);

      expect(committed, 0);
      expect(gate.latestModelFor(1, base)?.title, 'Updated');

      gate.cancelGeneration();
      flight.cancelActiveFlight();
      await tester.pump();

      expect(committed, 0);
      expect(settledActionRan, isFalse);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'WorkDetailView preheat starts 150ms debounce only after flight settles',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final flight = VelaPosterFlightController();
      addTearDown(flight.dispose);
      final client = _DeferredClient();
      final store = _FakeRuleStore(_sampleSnapshotJson());
      final wsController = StreamWorkspaceController();

      await tester.pumpWidget(
        _wrap(
          flight: flight,
          child: StreamWorkspace(
            controller: wsController,
            workspaceStore: store,
            storeFactory: () => BangumiDiscoveryStore(client: client),
          ),
        ),
      );
      await tester.pump();
      final readsBefore = store.readCount;
      final originContext = tester.element(find.byKey(const ValueKey('flight-origin-card')));
      flight.captureSource(workKey: 'bangumi:1', sourceContext: originContext);
      expect(flight.isTransitioning, isTrue);

      wsController.openSubject(root);
      await tester.pump();
      // Let loadWorkDetail complete its single initial snapshot read while flying.
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      final readsAfterLoad = store.readCount;
      expect(readsAfterLoad, greaterThanOrEqualTo(readsBefore + 1));

      // Even after 250 ms (> 150 ms debounce), preheat stays blocked while flying.
      await tester.pump(const Duration(milliseconds: 250));
      expect(store.readCount, readsAfterLoad);

      // Settle flight: buffered detail commits & preheat debounce starts now,
      // so 100 ms later preheat still has not fired.
      flight.cancelActiveFlight();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(store.readCount, readsAfterLoad);

      // Past 150 ms after settle: WorkDetailView's preheat fires once.
      await tester.pump(const Duration(milliseconds: 60));
      expect(store.readCount, readsAfterLoad + 1);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
