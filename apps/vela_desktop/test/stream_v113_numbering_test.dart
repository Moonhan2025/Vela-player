import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/stream_search_query_planner.dart';
import 'stream_session_binding_test.dart' show streamFixtures;
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/playback.dart';

import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/bangumi_series_graph.dart';

void main() {
  test('A12 filtered menu retains original upstream index and sticky success', () {
    final routes = StreamPlaybackState.roadRoutes([
      for (final i in [1, 2])
        StreamRuleChapterRoad(index: i, number: i + 1, name: 'road$i',
            episodes: const [StreamRuleChapter(name: '01')]),
    ], 2);
    expect(routes.map((r) => r.routeId), ['stream-index:1', 'stream-index:2']);
    expect(routes.last.detailLabel, contains('上次成功'));
  });
  test('B206 original survives alias expansion before 16 keyword cap', () {
    const name = '轻音少女!!';
    const original = 'けいおん！！';
    final aliases = StreamWorkAliases([name, ...AnimeAliasCatalog.aliasesFor(name), original],
        originalTitle: original);
    expect(StreamSearchQueryPlanner.plan(title: name, aliases: aliases,
        rememberedQueries: ['记忆甲', '记忆乙']).take(16), contains(original));
    for (final memory in [<String>[], ['记忆甲', '记忆乙']]) {
      final plan = StreamSearchQueryPlanner.plan(title: name, aliases: aliases,
          originalTitle: original, rememberedQueries: memory);
      expect(plan.take(16), containsAll([name, original, ...memory]));
    }
  });
  test('manual search confirmation survives a real next-episode handoff', () async {
    final f = streamFixtures;
    final h = await f.start();
    addTearDown(h.close);
    final rule = f.rule(name:'Alpha',host:'alpha');
    final base = f.intent(rules:[rule]);
    final item = StreamRuleSearchItem(name:'Target Work S2',url:rule.baseUri!.resolve('/r1/work/1'));
    final manual = StreamPlayIntent(workId:base.workId,chapters:base.chapters,
      selectedEpisode:base.selectedEpisode,rules:[rule],manualRuleId:rule.document.id,
      manualWorkItem:item,manualWorkIndex:0,manualWorkKeyword:'manual alias');
    expect((await f.open(h,manual)).opened,isTrue);
    h.server.episodeName = '第二季 第2集';
    h.server.failSearch = true;
    final before = h.server.requests.length;
    final next = h.controller.playNextLocalEpisode(silent:true);
    await f.wait(() => h.backend.openRequests.length == 2);
    h.backend.emitState(f.video(h.backend.openRequests.last.uri,const Duration(seconds:1)));
    await next;
    final stages = h.server.requests.skip(before).map((r)=>r.stage);
    expect(stages,isNot(contains(StreamRuleStageKind.search)));
    expect(stages,contains(StreamRuleStageKind.play));
    expect(h.leases.issued,2);
  });
  test('only a unique TV prequel yields translated second season candidates', () {
    BangumiSeriesNode node(int id) => (subject:BangumiSubjectCandidate(id:id,
      name:id==1?'新篇':'原作',nameCn:''), depth:id==1?0:1, parentId:id==1?null:1,
      relation:id==1?null:BangumiSeriesRelation.prequel, airDate:null, season:null, part:null);
    BangumiSeriesGraph graph(int n) => (rootId:1, rejectedIds:const <int>{}, prequels:{1:{for(var i=2;i<=n;i++) i}}, nodes:[for(var i=1;i<=n;i++) node(i)],
        complete:true,truncated:false,fetchedAt:DateTime.utc(2026));
    const lookup = {2:BangumiSubjectCandidate(id:2,name:'Original',nameCn:'原著')};
    expect(subtitleSequelQueries(graph(2),'TV',lookup),containsAll(['原作 第二季','Original 第二季']));
    expect(subtitleSequelQueries(graph(3),'TV',lookup),isEmpty);
    expect(subtitleSequelQueries(graph(2),'MOVIE',lookup),isEmpty);
  });
  test('stable identity ignores display changes and separates sources', () {
    String? key(String name,String id) => StreamPlaybackState.numberingKey(StreamRuleSearchItem(name:name,id:id));
    expect(key('a','1'),key('b','1'));
    expect(key('a','1'),isNot(key('a','2')));
  });
  test('total timeout retains iframe depth without arbitrary details', () {
    final message = StreamSessionBinding.failureMessage(const StreamOpenResult(
      outcome: StreamOpenOutcome.failed, failureHint:'webview_iframe_failed:iframe:3',
      shardFailures:{StreamOpenShardFailure.totalTimeout},
      stats:StreamOpenStats(configuredCandidates:1,selectableCandidates:1,queriedCandidates:1,
        qualifiedCandidates:1,qualifiedAttempts:1,openAttempts:0,authRefreshes:0,businessFailures:0,shardFailures:1)));
    expect(message,contains('3'));
    expect(message,isNot(contains('webview')));
  });
}
