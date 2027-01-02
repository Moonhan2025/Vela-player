import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/index.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/stream_source_probe_pool.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/home_landing_slot.dart';
import 'package:vela_desktop/src/ui/vela_shell_page.dart';
import 'package:vela_desktop/src/ui/workspace/search/search_host.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace.dart';
import 'package:vela_desktop/src/ui/workspace/search/workspace_search_page.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_view.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_models.dart';

import '../../m2_shell_integration_w6_test.dart' show emptyShellFixture;

import '../playback_orchestrator/fixtures/direct_probe.dart' show directProbeFixtures;

void main() {
  late AppearanceStore appearance;
  late ShortcutCoordinator shortcuts;
  late Directory dir;
  late List<http.Request> requests;
  late int stores;
  final search = find.byType(WorkspaceSearchPage);
  final field = find.descendant(of: search, matching: find.byType(TextField));
  final sidebar = find.byKey(const ValueKey('workspace-sidebar-search'));
  final discovery = find.byKey(const ValueKey('workspace-sidebar-tab-discovery'));

  Future<void> render(WidgetTester t) async {
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    await t.pump();
  }

  Future<void> tap(WidgetTester t, Finder finder) async {
    await t.tap(finder);
    await render(t);
  }

  Future<void> escape(WidgetTester t) async {
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await render(t);
  }

  Future<void> mount(WidgetTester t, {bool replace = false}) async {
    if (!replace) {
      final previous = VelaNetworkSettingsStore.instance;
      VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(persistToDisk: false);
      addTearDown(() => VelaNetworkSettingsStore.instance = previous);
      dir = Directory.systemTemp.createTempSync('vela_search_');
      addTearDown(() => dir.deleteSync(recursive: true));
      appearance = AppearanceStore(directory: dir);
      shortcuts = ShortcutCoordinator(directory: dir);
      addTearDown(appearance.dispose);
      addTearDown(shortcuts.dispose);
      await t.binding.setSurfaceSize(const Size(1280, 850));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.runAsync(() async {
        await appearance.load();
        await appearance.setDefaultStartTab(WorkspaceStartTab.library);
        await appearance.setNavLayout(WorkspaceNavLayout.sidebar);
        await shortcuts.load();
      });
      requests = [];
      stores = 0;
    }
    final player = emptyShellFixture(dir).controller;
    addTearDown(player.dispose);
    await t.pumpWidget(MaterialApp(
      home: VelaShellPage(
        controller: player,
        startupArgs: const ['skip'],
        appearanceStore: appearance,
        shortcutCoordinator: shortcuts,
        onlineDiscoveryHeroLoader: () async => const [],
        streamStoreFactory: () {
          stores++;
          return BangumiDiscoveryStore(client: HttpBangumiSearchClient(
            client: MockClient((r) async {
              requests.add(r);
              final offset = int.tryParse(r.url.queryParameters['offset'] ?? '') ?? 0;
              return http.Response(jsonEncode({
                'total': 40, 'offset': offset, 'limit': 20,
                'data': [
                  for (var i = offset + 1; i <= offset + 20; i++)
                    {'id': i, 'name': 'Orbit $i', 'type': 2, 'date': '2024-03-01'},
                ],
              }), 200, headers: {'content-type': 'application/json'});
            }),
          ));
        },
      ),
    ));
    await render(t);
  }

  testWidgets('discovery index uses one full editor and Esc restores its exact pane', (t) async {
    await mount(t);
    await tap(t, discovery);
    final pane = t.state(find.byType(StreamDiscoveryView));
    final count = requests.length;
    await tap(t, find.text('番剧索引'));
    expect(field, findsOneWidget);
    expect(find.text('筛选与排序'), findsOneWidget);
    expect(find.byType(StreamDiscoveryView), findsNothing);
    expect(requests, hasLength(count));
    await escape(t);
    expect(t.state(find.byType(StreamDiscoveryView)), same(pane));
    expect(requests, hasLength(count));
  });

  testWidgets('rapid reopen before the next frame restores the visible discovery index focus', (t) async {
    await mount(t);
    await tap(t, discovery);
    final index = find.text('番剧索引');
    final focus = Focus.of(t.element(index), createDependency: false);
    focus.requestFocus();
    await t.pump();
    expect(focus.hasPrimaryFocus, isTrue);
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await render(t);
    expect(field, findsOneWidget);
    final ws = t.widget<HomeLandingSlot>(find.byType(HomeLandingSlot)).workspaceCoordinator!;
    final count = requests.length;
    expect(ws.navigation.back(), isTrue);
    ws.navigation.browse(WorkspacePage.search);
    await render(t);
    expect(t.widget<TextField>(field).focusNode!.hasFocus, isTrue);
    await escape(t);
    expect(index, findsOneWidget);
    expect(focus.hasPrimaryFocus, isTrue);
    expect(requests, hasLength(count));
  });

  testWidgets('cold local stays offline and filtered paging returns from detail without a new feed', (t) async {
    await mount(t);
    await tap(t, sidebar);
    expect(find.text('综合'), findsOneWidget);
    await t.enterText(field, 'Orbit');
    await tap(t, find.text('番剧'));
    await tap(t, find.text('在线目录'));
    await tap(t, find.text('仅本地'));
    await tap(t, find.text('在线目录'));
    expect(stores, 0);
    expect(requests, isEmpty);
    await tap(t, find.text('筛选与排序'));
    await t.enterText(find.byType(TextFormField).at(2), '2024');
    await tap(t, find.text('应用'));
    expect(stores, 1);
    expect(requests.single.url.path, '/v0/search/subjects');
    await tap(t, find.text('加载更多'));
    expect(requests.last.url.queryParameters['offset'], '20');
    expect(find.text('第 2 页'), findsNothing);
    final list = find.descendant(of: search, matching: find.byType(ListView));
    await t.scrollUntilVisible(find.text('Orbit 39'), 380,
        scrollable: find.descendant(of: list, matching: find.byType(Scrollable)).first);
    await render(t);
    final offset = t.widget<ListView>(list).controller!.offset;
    expect(offset, greaterThan(0));
    await tap(t, find.text('Orbit 39'));
    expect(find.byType(WorkDetailView), findsOneWidget);
    final count = requests.length;
    await escape(t);
    expect(t.widget<TextField>(field).controller!.text, 'Orbit');
    expect(find.text('第 2 页'), findsNothing);
    expect(find.text('已筛选 · 修改'), findsOneWidget);
    expect(find.text('Orbit 39'), findsOneWidget);
    expect(t.widget<ListView>(list).controller!.offset, offset);
    expect(FocusManager.instance.primaryFocus?.context
        ?.findAncestorWidgetOfExactType<WorkspaceSearchPage>(), isNotNull);
    expect(requests, hasLength(count));
    expect(stores, 1);
    await escape(t);
    expect(search, findsNothing);
    await tap(t, discovery);
    expect(find.byType(StreamDiscoveryView), findsOneWidget);
  });

  testWidgets('cold explicit source action without rules offers retry without a feed or manager', (t) async {
    await mount(t);
    await tap(t, sidebar);
    await t.enterText(field, 'Orbit');
    await tap(t, find.text('番剧'));
    await tap(t, find.text('播放来源'));
    expect(find.text('直搜播放来源和本地番剧库'), findsNothing);
    await tap(t, find.text('搜索播放来源'));
    expect(stores, 1);
    expect(requests, isEmpty);
    expect(find.textContaining('播放来源不可用'), findsOneWidget);
    expect(t.widget<TextField>(field).controller!.text, 'Orbit');
    await escape(t);
    expect(search, findsNothing);
  });

  testWidgets('cold request loses authority on controller replacement and early close', (t) async {
    await mount(t);
    await tap(t, sidebar);
    final actions = t.widget<WorkspaceSearchPage>(search).actions;
    expect(actions.loadSearch, isNotNull);
    await t.enterText(field, 'Orbit');
    await t.pump();
    await t.tap(find.text('在线搜索'));
    await mount(t, replace: true);
    expect(requests, isEmpty);
    await tap(t, sidebar);
    expect(t.widget<TextField>(field).controller!.text, isEmpty);
    await actions.searchSources!('Orbit', () => true);
    await render(t);
    expect(requests, isEmpty);
    expect(find.textContaining('播放来源不可用'), findsNothing);
  });

  testWidgets('hidden discovery chooser requires one current explicit selection', (t) async {
    await t.binding.setSurfaceSize(const Size(1280, 850));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final previous = VelaNetworkSettingsStore.instance;
    VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(persistToDisk: false);
    addTearDown(() => VelaNetworkSettingsStore.instance = previous);
    final memory = directProbeFixtures.store();
    final importer = StreamRuleBindingController(
      readSnapshot: memory.readRuleSnapshot, writeSnapshot: memory.writeRuleSnapshot,
    );
    await importer.initialize();
    importer.previewImport([
      jsonEncode(directProbeFixtures.rule(name: 'Fixture', host: 'alpha')),
    ]);
    expect(await importer.confirmImport(), isTrue);
    importer.dispose();

    final paths = <Uri>[];
    final probe = directProbeFixtures.client((r) async {
      paths.add(r.uri);
      return StreamRuleHttpResult.success(StreamRuleTransportResponse(
        finalUri: r.uri, statusCode: 200,
        bodyText: r.uri.path.endsWith('/search')
            ? '<root><li class="hit"><span class="name">Orbit Match</span><a href="/series">go</a></li></root>'
            : '<root><div class="road"><a href="/one">1</a><a href="/two">2</a></div></root>',
      ));
    });
    final controller = StreamWorkspaceController();
    final metadata = <Uri>[];
    final store = BangumiDiscoveryStore(client: HttpBangumiSearchClient(
      client: MockClient((r) async {
        metadata.add(r.url);
        return http.Response('', 503);
      }),
    ));
    addTearDown(store.client.close);
    late StateSetter update;
    var selected = 0;
    var current = true;
    final host = SearchHost(controller,
      mount: () => fail('workspace already attached'),
      current: () => current && selected == 0,
      selected: () => update(() => selected++),
    );
    await t.pumpWidget(MaterialApp(
      home: VelaAppearanceScope(
        tokens: VelaVisualTokens.fromPreferences(const AppearancePreferences(reduceMotion: true)),
        child: Scaffold(body: StatefulBuilder(builder: (_, setState) {
          update = setState;
          return Offstage(offstage: selected == 0, child: TickerMode(
            enabled: selected != 0, child: ExcludeFocus(
              excluding: selected == 0,
              child: StreamWorkspace(
                controller: controller, workspaceStore: memory, repositoryResolver: () async => null,
                storeFactory: () => store, sourceProbePool: StreamSourceProbePool(httpClient: probe),
                onPlayIntent: (_) async => fail('details must not start playback'),
              ),
            ),
          ));
        })),
      ),
    ));
    Future<void> until(Finder target) async {
      for (var i = 0; i < 90 && target.evaluate().isEmpty; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
        await t.pump(const Duration(milliseconds: 80));
      }
      await render(t);
      expect(target, findsOneWidget);
    }

    final match = find.text('Orbit Match');
    expect(metadata, isEmpty);
    expect(paths, isEmpty);
    final first = host.sources('Orbit', () => true);
    await until(match);
    await escape(t);
    await first;
    expect(selected, 0);
    expect(match, findsNothing);
    final stale = host.sources('Orbit', () => true);
    await until(match);
    current = false;
    await tap(t, match);
    expect(selected, 0);
    final count = paths.length;
    await tap(t, find.byKey(const ValueKey('work-source-probe-refresh')));
    expect(paths, hasLength(count));
    await escape(t);
    await stale;
    current = true;
    final choice = host.sources('Orbit', () => true);
    await until(match);
    Iterable<String?> words() =>
        paths.where((u) => u.path.endsWith('/search')).map((u) => u.queryParameters['q']);
    expect(words(), ['Orbit', 'Orbit', 'Orbit']);
    await tap(t, match);
    await choice;
    await until(find.byKey(const ValueKey('work-detail-chapter-ep2')));
    expect(selected, 1);
    // The existing detail resolver checks the selected work's full title.
    expect(words(), ['Orbit', 'Orbit', 'Orbit', 'Orbit Match']);
    expect(metadata, isEmpty);
    await t.pumpWidget(const SizedBox());
  });
}
