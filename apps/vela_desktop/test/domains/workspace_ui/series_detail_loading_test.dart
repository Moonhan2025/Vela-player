import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_directory_discovery.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/bangumi_series_graph.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_source_probe_pool.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart' show StreamFavorite;
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/navigation.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/playback.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/session.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';

import '../../stream_f1_v112_test.dart' show respond, source;
import '../../stream_play_request_test.dart' hide main;
import '../catalog_metadata/fixtures/series_graph_response.dart' show reply, root;

class _Interleaved extends HttpBangumiSearchClient {
  _Interleaved() : super(client:MockClient((r) async {
    if (r.url.path == '/v0/subjects/1/characters') {
      return reply([{'id': 12, 'name': 'Alice', 'relation': '主角', 'actors': [{'name': 'VA'}]}]);
    }
    if (r.url.path == '/v0/subjects/1/persons') {
      return reply([{'id': 13, 'name': 'Bob', 'relation': '导演'}]);
    }
    if (r.url.path == '/v0/episodes') {
      return reply({'total':1,'data':[{'id':801,'type':0,'sort':1,'name':'First'}]});
    }
    if (r.url.path == '/v0/subjects/1') return reply({'id':1,'name':'Alpha','type':2,'eps':1,'platform':'TV'});
    return reply({'data':<Object>[],'total':0});
  }));
  final graph = Completer<BangumiSeriesGraph?>();
  final images = Completer<Map<int,String>>();
  bool graphStarted = false, imagesStarted = false;
  @override
  Future<BangumiSeriesGraph?> fetchSeriesGraph(BangumiSubjectCandidate root,
      {bool bypassCache=false,Future<void>? abortTrigger}) {
    graphStarted = true;
    return graph.future;
  }
  @override
  Future<Map<int,String>> fetchEpisodeStills(int subjectId,{String? name,String? nameCn,
      List<String> aliases=const [],int? year,int? episodeCount,String? format,
      Map<int,DateTime?> airDates=const {},bool catalogComplete=false,int? seasonNumber,
      Future<void>? abortTrigger}) {
    imagesStarted = true;
    return images.future;
  }
}

class _RuleStore extends Fake implements StreamWorkspaceStore {
  _RuleStore(this.snapshot);
  final String snapshot;
  @override
  Future<String?> readRuleSnapshot() async => snapshot;
  @override
  Future<List<StreamFavorite>> listFavorites({int limit=500}) async => [];
}

void main() {
  group('series stills integration', () {
    testWidgets('B204 rules return cancels loading and allows retry', (tester) async {
      final client = _Interleaved();
      await tester.pumpWidget(MaterialApp(home: VelaAppearanceScope(
        tokens: VelaVisualTokens.fromPreferences(const AppearancePreferences(reduceMotion: true)),
        child: Scaffold(body: StreamWorkspace(controller: StreamWorkspaceController()..openSubject(root),
          storeFactory: () => BangumiDiscoveryStore(client: client))))));
      for (var i = 0; i < 12; i++) { await tester.pump(const Duration(milliseconds: 50)); }
      final state = tester.state<StreamNavigationState>(find.byType(StreamWorkspace));
      state.showRelations();
      expect(state.workModel!.relatedLoading, isTrue);
      state.openRules(returnTo: StreamPane.work);
      state.backFromRules();
      expect(state.workModel!.relatedLoading, isFalse);
      client.graphStarted = false;
      state.showRelations();
      expect(client.graphStarted, isTrue);
      await tester.pumpWidget(const SizedBox());
    });
    testWidgets('all failed offers a user-triggered chooser for restricted sources only', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280,1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      addTearDown(StreamRuleRoute.clear);
      final client = _Interleaved();
      final rules = [source('locked'),source('plain')];
      final store = _RuleStore(StreamRuleBindingSnapshot(autoSelectSource:true,
        rules:[for(final r in rules) StreamRuleStoredRule(document:r.document,enabled:true,compiled:r)]).toJsonString());
      StreamPlayIntent? attempted;
      Future<StreamSessionResult?> fail(StreamPlayIntent intent) async {
        attempted = intent;
        StreamRuleRoute.restricted[rules.first.document.id] = 'challenge_detected';
        return const StreamSessionResult(outcome:StreamSessionOutcome.failed);
      }
      await tester.pumpWidget(MaterialApp(home:VelaAppearanceScope(
        tokens:VelaVisualTokens.fromPreferences(const AppearancePreferences(reduceMotion:true)),
        child:Scaffold(body:StreamWorkspace(controller:StreamWorkspaceController()..openSubject(root),
          workspaceStore:store,onPlayIntent:fail,sourceProbePool:StreamSourceProbePool(
            httpClient:FakeRuleHttpClient(respond)),storeFactory:()=>BangumiDiscoveryStore(client:client))))));
      for(var i=0;i<12;i++) { await tester.pump(const Duration(milliseconds:50)); }
      final state = tester.state<StreamPlaybackState>(find.byType(StreamWorkspace));
      final model = state.workModel!;
      final play = state.handleWorkPlay(WorkPlayRequest(workId:model.workId,seasonKey:null,
        chapterKey:model.allChapters.first.chapterKey,generation:model.generation,
        startPositionMs:0,reason:WorkPlayReason.chapterTap));
      await tester.pump();
      await tester.pump(const Duration(milliseconds:400));
      expect(attempted!.manualRuleId,isNull);
      expect(find.byType(SimpleDialog),findsNothing);
      await tester.tap(find.byKey(const ValueKey('stream-verify-failed-source')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds:400));
      expect(find.descendant(of:find.byType(SimpleDialog),matching:find.text('locked')),findsOneWidget);
      expect(find.descendant(of:find.byType(SimpleDialog),matching:find.text('plain')),findsNothing);
      await tester.tapAt(const Offset(10,10));
      await tester.pump(const Duration(milliseconds:400));
      await play;
      await tester.pumpWidget(const SizedBox());
    });
    for (final graphFirst in [true,false]) {
      testWidgets('live detail merges concurrent graph and stills graphFirst=$graphFirst', (tester) async {
        await tester.binding.setSurfaceSize(const Size(1280,1000));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final client = _Interleaved();
        final controller = StreamWorkspaceController()..openSubject(root);
        await tester.pumpWidget(MaterialApp(home:VelaAppearanceScope(
          tokens:VelaVisualTokens.fromPreferences(const AppearancePreferences(reduceMotion:true)),
          child:Scaffold(body:StreamWorkspace(controller:controller,
            storeFactory:()=>BangumiDiscoveryStore(client:client))))));
        Future<void> settle() async {
          for (var i=0;i<12;i++) { await tester.pump(const Duration(milliseconds:50)); }
        }
        await settle();
        WorkDetailViewModel model() => tester.widget<WorkDetailView>(find.byType(WorkDetailView)).model;
        final generation = model().generation;
        expect(model().allChapters,isNotEmpty);
        await tester.tap(find.text('关联系列'));
        await settle();
        expect(client.imagesStarted && client.graphStarted,isTrue);
        const still = 'https://image.tmdb.org/t/p/w500/fixture.jpg';
        void complete(bool graph) {
          if (graph) {
            client.graph.complete((rootId:1,rejectedIds:const <int>{},prequels:const <int, Set<int>>{},nodes:[(
              subject:const BangumiSubjectCandidate(id:2,name:'Beta',nameCn:''),
              depth:1,parentId:1,relation:BangumiSeriesRelation.sequel,airDate:null,season:null,part:null,
            )],complete:true,truncated:false,fetchedAt:DateTime.utc(2026)));
          } else {
            client.images.complete({1:still});
          }
        }
        complete(graphFirst);
        await settle();
        expect(model().relatedGroups.isNotEmpty,graphFirst);
        expect(model().allChapters.first.stillUrl == still,!graphFirst);
        complete(!graphFirst);
        await settle();
        expect(model().relatedGroups['主线']!.single.id,2);
        expect(model().allChapters.first.stillUrl,still);
        expect(model().generation,generation);
        expect(model().relatedLoading,isFalse);
        await tester.tap(find.text('角色'));
        await settle();
        expect(find.text('Alice'), findsOneWidget);
        expect(find.text('配音  VA'), findsOneWidget);
        await tester.tap(find.text('制作人员'));
        await settle();
        expect(find.text('Alice'), findsNothing);
        expect(find.text('Bob'), findsOneWidget);
        expect(find.text('导演'), findsOneWidget);
        await tester.tap(find.text('选集'));
        await settle();
        expect(model().allChapters.first.stillUrl, still);
        await tester.pumpWidget(const SizedBox());
      });
    }
    test('warm current after directory hit only fetches play page and cancels on exit', () async {
      final rule = source('warm');
      final client = FakeRuleHttpClient((r) => r.stage == StreamRuleStageKind.play
          ? fixtureOk('<script>player_aaaa={"url":"/warm.mp4"}</script>') : respond(r));
      final input = StreamEpisodeProbeInput(rules:[rule],work:fixtureWork(),
          episode:fixtureEpisode,httpClient:client);
      final sourceBinding = StreamProbeSource(input,rule);
      addTearDown(sourceBinding.session.closeOwnedOnce);
      final match = (await StreamEpisodeProbe(input,null)
          .runProbe(sourceBinding,StreamRequestCancellation())).match!;
      final warm = StreamNextEpisodePrefetcher();
      addTearDown(warm.dispose);
      final before = client.requests.length;
      expect(await warm.warmCurrent(input,match),isTrue);
      expect(client.requests.length,before+1);
      expect(client.requests.last.stage,StreamRuleStageKind.play);
      warm.cancel();
      expect(warm.take(input),isNull);
    });
    test('still replacement preserves graph and user position', () {
      final model = WorkDetailViewModel(workId:'1',title:'A',generation:9,
        relatedLoading:true, initialScrollOffset:54, selectedChapterKey:'ep1',
        resume: const WorkResumeViewData(chapterKey:'ep1',positionMs:30000));
      final next = model.withSeasons([]);
      expect(next.relatedLoading,isTrue);
      expect(next.relatedFailed,isFalse);
      expect(next.generation,9);
      expect(next.initialScrollOffset,54);
      expect(next.resume,same(model.resume));
      expect(next.selectedChapterKey,'ep1');
    });
  });

  group('work relations states', () {
    for (final state in ['正在查找关联系列…','暂无关联系列','关联系列加载失败，请刷新重试']) {
      testWidgets('relation state $state leaves other tabs functional', (tester) async {
        await tester.binding.setSurfaceSize(const Size(1200,1000));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.pumpWidget(MaterialApp(home: WorkDetailView(
          model:WorkDetailViewModel(workId:'w',title:'作品',
            relatedLoading:state.startsWith('正在'),relatedFailed:state.contains('失败')))));
        await tester.tap(find.text('关联系列'));
        await tester.pumpAndSettle();
        expect(find.text(state),findsOneWidget);
        await tester.tap(find.text('选集'));
        await tester.pumpAndSettle();
        expect(find.text(state),findsNothing);
      });
    }
    testWidgets('relations preserve chapters and open selected subject', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200,1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      int? opened;
      final model = WorkDetailViewModel(workId:'a', title:'甲', relatedGroups: const {
        '主线':[BangumiSubjectCandidate(id:2,name:'乙',nameCn:'乙篇')],
      });
      await tester.pumpWidget(MaterialApp(home: WorkDetailView(
        model:model.withSeasons(model.seasons), onOpenRelatedSubject:(s)=>opened=s.id)));
      expect(find.text('乙篇'), findsNothing);
      await tester.tap(find.text('关联系列'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('乙篇'));
      expect(opened, 2);
    });
  });
}
