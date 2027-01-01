import 'package:flutter_test/flutter_test.dart';
import 'dart:convert';

import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_repository_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_source_snapshot_binding.dart';
import 'stream_play_request_test.dart' show fixtureCompile, fixtureRulePayload;
import 'stream_session_binding_test.dart' show streamFixtures;
import 'package:flutter/services.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/ui/workspace/stream_repository/source_tabs.dart';
import 'package:vela_desktop/src/media/stream_source_collection/validation.dart';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_desktop/src/media/stream_repository_index.dart';
import 'package:vela_desktop/src/quality/network_settings.dart';
import 'package:vela_desktop/src/ui/workspace/stream_repository_view.dart';
import 'stream_f1_v112_test.dart' show source;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('manual play page waits for user and retries with a verified memory scope', () async {
    final f = streamFixtures;
    final rule = f.rule(name:'manual',host:'alpha');
    final previous = VelaNetworkSettingsStore.instance;
    VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
      persistToDisk:false,initial:const VelaNetworkSettings(streamRuleProxyMode:StreamRuleProxyMode.direct));
    const channel = MethodChannel('vela/webview_sniffer');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel,null);
      VelaNetworkSettingsStore.instance = previous;
    });
    final h = await f.start();
    addTearDown(h.close);
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel,(call) async {
      calls.add(call.method);
      if (call.method != 'capturePage' || call.arguments['mode'] != 'manual_verify') {
        return {'errorCode':'navigation_failed'};
      }
      h.server.playPageOverride = null;
      return {'status':'verified','userAgent':'fixture-browser','cookies':[
        {'name':'session','value':'pass','domain':rule.baseUri!.host,
          'path':'/','secure':true,'httpOnly':true},
      ]};
    });
    h.server.playPageOverride = '<form id="challenge-form">Verify you are human</form>';
    final session = h.controller.streamPlaybackSession;
    final task = h.controller.openStreamPlay(f.intent(rules:[rule],manualRuleId:rule.document.id));
    await f.wait(()=>session.streamWebViewChallenge.value!=null || calls.isNotEmpty);
    expect(calls,isEmpty);
    expect(h.backend.openRequests,isEmpty);
    await session.openStreamWebViewChallenge();
    await f.wait(()=>h.backend.openRequests.isNotEmpty);
    h.backend.emitState(f.video(h.backend.openRequests.last.uri,const Duration(seconds:1)));
    expect((await task).opened,isTrue);
    expect(session.streamWebViewChallenge.value,isNull);
    expect(calls,['capturePage']);
    final route = StreamRuleRoute(rule);
    expect(route.verified,isTrue);
    final scope = route.scope(await route.resolve());
    expect(StreamRuleRoute.jar.headersFor(scope,rule.baseUri!.resolve('/media/alpha.m3u8')),
      {'Cookie':'session=pass','User-Agent':'fixture-browser'});
  });
  test('same-host WebView race sends each resolved exit and never offers interaction', () async {
    final f = streamFixtures;
    final rules = [for(final name in ['direct','proxy']) f.rule(name:name,host:'alpha',webview:true)];
    final previous = VelaNetworkSettingsStore.instance;
    VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
      persistToDisk:false, initial:VelaNetworkSettings(proxyMode:VelaProxyMode.custom,
        customProxyUrl:'http://proxy.invalid:8101',streamSourceRoutes:{
          rules.first.document.id:StreamSourceNetworkRoute.direct,
          rules.last.document.id:StreamSourceNetworkRoute.proxy,
        }));
    const channel = MethodChannel('vela/webview_sniffer');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final modes = <String>[];
    final flags = <bool>[];
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel,null);
      VelaNetworkSettingsStore.instance = previous;
    });
    messenger.setMockMethodCallHandler(channel,(call) async {
      if (call.method == 'sniffMediaPage') {
        modes.add(call.arguments['proxyMode'] as String);
        flags.add(call.arguments['interactiveChallengeAllowed'] as bool);
      }
      return {'errorCode':'challenge_detected'};
    });
    final h = await f.start();
    addTearDown(h.close);
    expect((await h.controller.openStreamPlay(f.intent(rules:rules))).opened,isFalse);
    expect(modes,unorderedEquals(['direct','custom']));
    expect(flags,[false,false]);
    expect(StreamRuleRoute.restricted.keys,containsAll(rules.map((r)=>r.document.id)));
  });

  testWidgets('delisted action persists only disabled flags in SQLite', (tester) async {
    final h = (await tester.runAsync(() => streamFixtures.start()))!;
    addTearDown(h.close);
    final binding = StreamSourceSnapshotBinding(repositoryResolver:() async => h.repo);
    final rules = [for (final name in ['retired','active'])
      fixtureCompile(fixtureRulePayload(name:name,extra:{if(name=='retired') 'status':'delisted'}))];
    final snapshot = StreamSourceSnapshotAggregate.empty().copyWith(
      ruleBinding:StreamRuleBindingSnapshot(rules:[for (final rule in rules)
        StreamRuleStoredRule(document:rule.document,compiled:rule,enabled:true)]));
    final saved = await tester.runAsync(() => binding.confirm(binding.previewFrom(null,snapshot)));
    expect(saved!.outcome,StreamRuleSnapshotSaveOutcome.added);
    await tester.binding.setSurfaceSize(const Size(1300,1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(home:VelaAppearanceScope(
      tokens:VelaVisualTokens.fromPreferences(AppearancePreferences.defaults),
      child:Scaffold(body:StreamRepositoryBindingView(
        repositoryResolver:() async => h.repo,initialTab:StreamRepositoryTab.installed)))));
    Future<void> settle() async {
      for (var n=0;n<30;n++) {
        await tester.pump(const Duration(milliseconds:40));
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds:5)));
      }
    }
    await settle();
    final button = find.text('一键停用已下架来源');
    expect(button,findsOneWidget);
    await tester.ensureVisible(button);
    await tester.tap(button);
    await settle();
    expect(button,findsNothing);
    final latest = await tester.runAsync(() => h.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey));
    final read = StreamSourceSnapshotCodec.decode(jsonEncode(latest!.rules)).ruleBinding;
    expect({for (final rule in read.rules) rule.document.name:rule.enabled},{'retired':false,'active':true});
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets('installed row exposes verification, duplicate and route settings', (tester) async {
    final previous = VelaNetworkSettingsStore.instance;
    final store = VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(persistToDisk:false);
    addTearDown(() => VelaNetworkSettingsStore.instance = previous);
    await tester.binding.setSurfaceSize(const Size(1300,1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final rule = source('alpha');
    final entry = const StreamRepositoryIndexParser().parseJson(
        '[{"name":"alpha","version":"1","useNativePlayer":true,"antiCrawlerEnabled":false,"author":"fixture","lastUpdate":"2026-01-01"}]').entries.single;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: StreamRepositoryView(
      model: StreamRepositoryViewModel(initialTab:StreamRepositoryTab.installed, installed:[
        StreamRepositorySourceViewData(repositoryId:'a',repositoryName:'A',entry:entry,
          rule:rule,duplicateHost:true,deprecated:true,installedVersion:'1'),
      ]),
    ))));
    await tester.pumpAndSettle();
    expect(find.text('手动验证'),findsOneWidget);
    expect(find.text('同一站点有多个来源'),findsOneWidget);
    expect(find.text('上游已停用'),findsOneWidget);
    expect(find.textContaining('片源默认'), findsOneWidget);
    await tester.tap(find.text('跟随全局').hitTestable());
    await tester.pumpAndSettle();
    await tester.tap(find.text('强制直连').hitTestable().last);
    await tester.pumpAndSettle();
    expect(store.value.routeForRule(rule.document.id),StreamSourceNetworkRoute.direct);
    const channel = MethodChannel('vela/webview_sniffer');
    final messenger = tester.binding.defaultBinaryMessenger;
    addTearDown(() {
      StreamRuleRoute.clear();
      messenger.setMockMethodCallHandler(channel,null);
    });
    var opened = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'capturePage') return null;
      opened++;
      expect(call.arguments['mode'],'manual_verify');
      expect(call.arguments['proxyMode'],'direct');
      return {
        'status':'verified','userAgent':'fixture-agent',
        'cookies':[{'name':'session','value':'verified','domain':rule.baseUri!.host,
          'path':'/','secure':true,'httpOnly':true}],
      };
    });
    expect(opened,0);
    await tester.tap(find.text('手动验证'));
    await tester.pumpAndSettle();
    expect(opened,1);
    expect(find.text('手动验证（本次有效）'),findsOneWidget);
    expect(StreamRuleRoute(rule).verified,isTrue);
  });
  test('source labels distinguish restriction, network and playback', () {
    expect(StreamSourceAvailability.values.map(sourceAvailabilityLabel),
      ['可用','需手动验证','站点拦截（403）','域名不可达','播放异常','已停用']);
    expect(StreamSourceAvailability.playbackError.skipAutomaticRace,isFalse);
    expect(StreamSourceAvailability.unreachable.skipAutomaticRace,isTrue);
  });
}
