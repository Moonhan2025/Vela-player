import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/index.dart';
import 'package:vela_desktop/src/config/index.dart' show VelaNetworkSettingsStore;
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/shell/shell_command_palette_helper.dart';
import 'package:vela_desktop/src/ui/shell/workspace_shell/workspace_history_and_labels.dart';
import 'package:vela_desktop/src/ui/shell/workspace_shell/workspace_preferences_and_nav.dart';
import 'package:vela_desktop/src/ui/workspace/history/history_sections.dart';
import 'package:vela_desktop/src/ui/workspace/search/search_catalog.dart';
import 'package:vela_desktop/src/ui/workspace/search/search_result_projection.dart';
import 'package:vela_desktop/src/ui/workspace/search/workspace_search_page.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_view.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_models.dart';

class _Player extends Fake implements VelaPlayerController {
  @override
  bool mediaVisible = false;
}

const _series = CommandPaletteEntry(
  id: 'series:work', title: 'Local Show', kind: CommandPaletteEntryKind.recentWatch,
);

StreamDiscoveryPageResult _results(int start, {bool more = false, int count = 20}) =>
    StreamDiscoveryPageResult(
      status: StreamDiscoveryPageStatus.complete,
      items: [
        for (var id = start; id < start + count; id++)
          BangumiSubjectCandidate(id: id, name: 'Online $id', nameCn: ''),
      ],
      hasMore: more,
      nextCursor: more ? 'next-$start' : null,
    );

void main() {
  late _Player player;
  late ShellSearchActions actions;
  late List<StreamDiscoveryPageRequest> requests;
  late List<String> sourceQueries;
  late List<int> opened;
  late StreamDiscoveryPageLoader response;
  final field = find.descendant(of: find.byType(WorkspaceSearchPage), matching: find.byType(TextField));

  ShellSearchActions bind() => ShellSearchActions(
    controller: player,
    openSeries: (_) async => fail('unexpected local action'),
    openSource: (_) async => fail('source management is not a query'),
    openSettings: (_, _) => fail('settings'),
    openSubject: (subject) => opened.add(subject.id),
    openDiscoveryTab: () => fail('wrong return target'),
    openOnlineSourcesSegment: () => fail('rules'),
    loadSearch: (request) {
      requests.add(request);
      return response(request);
    },
    searchSources: (query, current) async {
      expect(current(), isTrue);
      sourceQueries.add(query);
    },
  );

  setUp(() {
    player = _Player();
    requests = [];
    sourceQueries = [];
    opened = [];
    response = (request) async => _results(1 + request.offset, more: request.page == 0);
    actions = bind();
    addTearDown(actions.dispose);
  });

  Widget host(Widget child) => MaterialApp(
    home: VelaAppearanceScope(
      tokens: VelaVisualTokens.fromPreferences(const AppearancePreferences(reduceMotion: true)),
      child: Scaffold(body: child),
    ),
  );

  testWidgets('discovery enters the same full page and restores the prior section without a fetch',
      (t) async {
    await t.binding.setSurfaceSize(const Size(1280, 850));
    addTearDown(() => t.binding.setSurfaceSize(null));
    late WorkspaceNavigation nav;
    late StateSetter update;
    var activeLoads = 0;
    final prior = FocusNode();
    addTearDown(prior.dispose);
    nav = WorkspaceNavigation(
      WorkspaceTab.discovery, controller: () => player, isDisposed: () => false,
      onChanged: () => update(() {}), schedule: () {}, publish: () {},
      reloadDrawer: (_) async {}, endpointCount: () => 0, onRequestCloseMediaForPalette: null,
    );
    await t.pumpWidget(host(StatefulBuilder(builder: (_, setState) {
      update = setState;
      final searching = nav.page == WorkspacePage.search;
      return Stack(children: [
        Offstage(offstage: searching, child: TickerMode(
          enabled: !searching,
          child: ExcludeFocus(excluding: searching, child: Focus(
            focusNode: prior,
            child: StreamDiscoveryView(
            onOpenIndex: nav.openIndex,
            initialSearchQuery: 'Show',
            onOpenSubject: (_) => fail('wrong navigation'),
            onManageSources: () => fail('management'),
            hasConfiguredSources: true,
            loadCurrentSeason: (_) async {
              activeLoads++;
              return _results(900, count: 1);
            },
            loadSearch: (_) => fail('index activation dispatched the old loader'),
            ),
          )),
        )),
        if (searching) WorkspaceSearchPage(
          key: nav.searchKey, entries: const [_series], version: 1,
          restore: nav.location, onClose: nav.back, isCurrent: () => searching, actions: actions,
        ),
      ]);
    })));
    await t.pumpAndSettle();
    expect(find.text('Online 900'), findsWidgets);
    prior.requestFocus();
    await t.pump();
    expect(prior.hasPrimaryFocus, isTrue);
    await t.tap(find.text('番剧索引'));
    await t.pumpAndSettle();
    expect(t.widget<TextField>(field).controller!.text, 'Show');
    expect(find.text('在线目录'), findsOneWidget);
    expect(find.text('筛选与排序'), findsOneWidget);
    expect(requests, isEmpty);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(field, findsNothing);
    expect(prior.hasFocus, isTrue);
    expect(find.text('Online 900'), findsWidgets);
    expect(activeLoads, 1);
    expect(requests, isEmpty);
    await t.pumpWidget(const SizedBox());
  });

  Widget page(GlobalKey<WorkspaceSearchPageState> key, [WorkspaceSearchLocation? restore]) =>
      host(WorkspaceSearchPage(
        key: key, entries: const [_series], version: 1, restore: restore,
        onClose: () {}, isCurrent: () => true, actions: actions,
      ));

  testWidgets('index filters, cursor, scroll and keyboard selection survive detail return',
      (t) async {
    await t.binding.setSurfaceSize(const Size(1100, 860));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final key = GlobalKey<WorkspaceSearchPageState>();
    await t.pumpWidget(page(key, discoveryIndexLocation('Show', null)));
    await t.pumpAndSettle();
    await t.tap(find.text('筛选与排序'));
    await t.pumpAndSettle();
    final fields = find.byType(TextFormField);
    await t.enterText(fields.at(0), 'A、B；C');
    await t.enterText(fields.at(2), '2024');
    await t.tap(find.text('默认'));
    await t.pumpAndSettle();
    await t.tap(find.text('评分').last);
    await t.pumpAndSettle();
    await t.tap(find.text('应用'));
    await t.pumpAndSettle();
    expect(requests.single.query, 'Show');
    final filters = requests.single.filters!;
    expect(filters.tagGroups, [['A', 'B'], ['C']]);
    expect(filters.from, DateTime.utc(2024));
    expect(filters.sort, 'score');
    await t.tap(find.text('加载更多'));
    await t.pumpAndSettle();
    expect(requests.last.filters, filters);
    expect(requests.last.cursor, 'next-1');
    expect(requests.last.offset, 20);
    expect(find.text('第 2 页'), findsNothing);
    final list = find.byType(ListView);
    expect(t.widget<ListView>(list).childrenDelegate.estimatedChildCount, 41);
    await t.scrollUntilVisible(find.text('Online 39'), 380, scrollable:
        find.descendant(of: list, matching: find.byType(Scrollable)).first);
    await t.pumpAndSettle();
    await t.tap(find.text('Online 39'));
    await t.pumpAndSettle();
    expect(opened, [39]);
    final location = key.currentState!.leave()!;
    expect(location.scope, SeriesScope.catalog);
    expect(location.scrollPx, greaterThan(0));
    expect(location.catalog.items, hasLength(40));
    await t.pumpWidget(const SizedBox());
    await t.pumpWidget(page(key, location));
    await t.pumpAndSettle();
    expect(find.text('第 2 页'), findsNothing);
    expect(find.text('Online 39'), findsOneWidget);
    expect(t.widget<ListView>(find.byType(ListView)).controller!.offset, location.scrollPx);
    expect(t.widget<TextField>(field).controller!.text, 'Show');
    key.currentState!.focusSearch();
    await t.pump();
    await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await t.pump();
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pump();
    expect(opened, [39, 40]);
    expect(requests, hasLength(2));
  });

  group('catalog network scope', () {
    const custom = 'https://catalog.example.test';
    late VelaNetworkSettingsStore policy;
    Future<void> switchTo(String base) async {
      await policy.update(policy.value.copyWith(bangumiBaseUrl: base));
    }

    setUp(() {
      final previous = VelaNetworkSettingsStore.instance;
      policy = VelaNetworkSettingsStore(persistToDisk: false);
      VelaNetworkSettingsStore.instance = policy;
      addTearDown(() => VelaNetworkSettingsStore.instance = previous);
    });

    testWidgets('an active query cannot finish into a different origin', (t) async {
      final key = GlobalKey<WorkspaceSearchPageState>();
      final delayed = Completer<StreamDiscoveryPageResult>();
      response = (_) => delayed.future;
      await t.pumpWidget(page(key, discoveryIndexLocation('Show', null)));
      await t.pumpAndSettle();
      await t.tap(find.text('在线搜索'));
      await t.pump();
      var aborted = false;
      unawaited(requests.single.abortTrigger.then((_) => aborted = true));
      await switchTo(custom);
      await t.pump();
      delayed.complete(_results(91, count: 1));
      await t.pumpAndSettle();
      expect(find.text('Online 91'), findsNothing);
      expect(aborted, isTrue);
      expect(requests, hasLength(1));
      expect(t.widget<TextField>(field).controller!.text, 'Show');
      response = (_) async => _results(31, count: 1);
      await t.tap(find.text('在线搜索'));
      await t.pumpAndSettle();
      expect(find.text('Online 31'), findsOneWidget);
      expect(requests.last.offset, 0);
      expect(opened, isEmpty);
    });

    testWidgets('a saved index cannot restore through an origin round trip', (t) async {
      await t.binding.setSurfaceSize(const Size(1100, 860));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await switchTo(custom);
      final key = GlobalKey<WorkspaceSearchPageState>();
      final filters = (
        sort: 'score', from: DateTime.utc(2024), until: null, tagGroups: const <List<String>>[],
        minScore: null, platform: null,
      );
      await t.pumpWidget(page(key, discoveryIndexLocation('Show', filters)));
      await t.pumpAndSettle();
      await t.tap(find.text('在线搜索'));
      await t.pumpAndSettle();
      await t.tap(find.text('加载更多'));
      await t.pumpAndSettle();
      expect(find.text('第 2 页'), findsNothing);
      expect(find.text('Online 1'), findsOneWidget);
      await t.tap(find.text('Online 1'));
      await t.pumpAndSettle();
      expect(opened, [1]);
      final location = key.currentState!.leave()!;
      await t.pumpWidget(const SizedBox());
      await switchTo('');
      await switchTo(custom);
      await t.pumpWidget(page(key, location));
      await t.pumpAndSettle();
      expect(find.text('第 2 页'), findsNothing);
      expect(find.text('Online 1'), findsNothing);
      expect(t.widget<TextField>(field).controller!.text, 'Show');
      expect(find.text('已筛选 · 修改'), findsOneWidget);
      expect(requests, hasLength(2));
      response = (_) async => _results(81, count: 1);
      await t.tap(find.text('在线搜索'));
      await t.pumpAndSettle();
      expect(requests.last.filters, filters);
      expect(requests.last.offset, 0);
      expect(requests.last.cursor, isNull);
      expect(find.text('Online 81'), findsOneWidget);
      expect(opened, [1]);
    });
  });

  for (final variant in ['partial', 'offline', 'stale']) {
    for (final continues in [false, true]) {
      testWidgets('retry keeps page and cursor on $variant with hasMore=$continues', (t) async {
        await t.binding.setSurfaceSize(const Size(1120, 860));
        addTearDown(() => t.binding.setSurfaceSize(null));
        final key = GlobalKey<WorkspaceSearchPageState>();
        final filters = (
          sort: 'score', from: DateTime.utc(2024), until: null, tagGroups: const <List<String>>[],
          minScore: null, platform: null,
        );
        final latePage = Completer<StreamDiscoveryPageResult>();
        response = (_) async => switch (requests.length) {
          1 => StreamDiscoveryPageResult(
            items: _results(1, count: 1).items,
            status: StreamDiscoveryPageStatus.complete, hasMore: true, nextCursor: 'A',
          ),
          2 => StreamDiscoveryPageResult(
            items: _results(2, count: 1).items, message: 'partial snapshot',
            status: variant == 'partial'
                ? StreamDiscoveryPageStatus.partial : StreamDiscoveryPageStatus.complete,
            offline: variant == 'offline', stale: variant == 'stale',
            hasMore: continues, nextCursor: continues ? 'B' : null,
          ),
          3 => await latePage.future,
          4 => StreamDiscoveryPageResult(
            items: _results(3, count: 1).items,
            status: StreamDiscoveryPageStatus.complete, hasMore: true, nextCursor: 'C',
          ),
          _ => _results(4, count: 1),
        };
        await t.pumpWidget(page(key, discoveryIndexLocation('Show', filters)));
        await t.pumpAndSettle();
        await t.tap(find.text('在线搜索'));
        await t.pumpAndSettle();
        await t.tap(find.text('加载更多'));
        await t.pumpAndSettle();
        expect(find.text('Online 1'), findsOneWidget);
        expect(find.text('Online 2'), findsOneWidget);
        expect(find.text('partial snapshot'), findsOneWidget);
        await t.tap(find.text('重试'));
        await t.pump();
        expect(requests, hasLength(3));
        expect(requests.last.page, 1);
        expect(requests.last.cursor, 'A');
        expect(find.text('Online 2'), findsOneWidget);
        await t.tap(find.text('取消'));
        await t.pumpAndSettle();
        expect(find.text('Online 2'), findsOneWidget);
        await t.tap(find.text('重试'));
        await t.pumpAndSettle();
        latePage.complete(_results(91, count: 1));
        await t.pumpAndSettle();
        expect(requests, hasLength(4));
        for (final retry in requests.skip(2)) {
          expect(retry.refresh, isTrue);
          expect(retry.page, 1);
          expect(retry.offset, 20);
          expect(retry.query, 'Show');
          expect(retry.filters, filters);
          expect(retry.cursor, 'A');
        }
        expect(find.text('第 2 页'), findsNothing);
        expect(find.text('Online 1'), findsOneWidget);
        expect(find.text('Online 2'), findsNothing);
        expect(find.text('Online 3'), findsOneWidget);
        expect(find.text('Online 91'), findsNothing);
        await t.tap(find.text('加载更多'));
        await t.pumpAndSettle();
        expect(requests.last.offset, 40);
        expect(requests.last.cursor, 'C');
        expect(requests.last.refresh, isFalse);
        expect(find.text('Online 4'), findsOneWidget);
      });
    }
  }

  testWidgets('local pages remain usable during an outage', (t) async {
    final key = GlobalKey<WorkspaceSearchPageState>();
    response = (request) async => StreamDiscoveryPageResult(
      items: _results(1 + request.offset, count: 1).items,
      status: StreamDiscoveryPageStatus.complete, localCaption: 'Local feed',
      offline: true, hasMore: true,
    );
    await t.pumpWidget(page(key, discoveryIndexLocation('Show', null)));
    await t.pumpAndSettle();
    await t.tap(find.text('在线搜索'));
    await t.pumpAndSettle();
    for (final offset in [20, 40]) {
      await t.tap(find.text('加载更多'));
      await t.pumpAndSettle();
      expect(requests.last.offset, offset);
      expect(find.text('重试'), findsNothing);
      expect(find.text('Online 1'), findsOneWidget);
      expect(find.text('Online ${1 + offset}'), findsOneWidget);
      expect(find.text('Local feed'), findsOneWidget);
    }
  });

  testWidgets('profile swap rejects late catalog even for an identical query', (t) async {
    final key = GlobalKey<WorkspaceSearchPageState>();
    final delayed = Completer<StreamDiscoveryPageResult>();
    response = (_) => delayed.future;
    await t.pumpWidget(page(key, discoveryIndexLocation('Show', null)));
    await t.pump();
    await t.tap(find.text('在线搜索'));
    await t.pump();
    var aborted = false;
    unawaited(requests.single.abortTrigger.then((_) => aborted = true));
    actions = bind();
    addTearDown(actions.dispose);
    await t.pumpWidget(page(key));
    await t.pump();
    expect(aborted, isTrue);
    expect(t.widget<TextField>(field).controller!.text, isEmpty);
    response = (_) async => _results(31, count: 1);
    await t.enterText(field, 'Show');
    await t.pump();
    await t.tap(find.text('在线搜索'));
    await t.pumpAndSettle();
    delayed.complete(_results(91, count: 1));
    await t.pumpAndSettle();
    expect(find.text('Online 31'), findsOneWidget);
    expect(find.text('Online 91'), findsNothing);
    expect(opened, isEmpty);
    expect(requests, hasLength(2));
  });

  testWidgets('combined source action is explicit and keeps local matches', (t) async {
    final key = GlobalKey<WorkspaceSearchPageState>();
    await t.pumpWidget(page(key));
    await t.enterText(field, 'Show');
    await t.pump();
    await t.tap(find.text('番剧'));
    await t.pump();
    await t.tap(find.text('播放来源'));
    await t.pump();
    expect(find.text('Local Show'), findsOneWidget);
    expect(sourceQueries, isEmpty);
    expect(find.text('直搜播放来源和本地番剧库'), findsNothing);
    await t.tap(find.text('搜索播放来源'));
    await t.pumpAndSettle();
    expect(sourceQueries, ['Show']);
    expect(find.text('Local Show'), findsOneWidget);
    expect(requests, isEmpty);
  });

  testWidgets('late optional series enrichment cannot alter a different scope', (t) async {
    final key = GlobalKey<WorkspaceSearchPageState>();
    final held = Completer<List<BangumiSubjectCandidate>>();
    var aborted = false;
    response = (_) async => StreamDiscoveryPageResult(
      items: _results(11, count: 1).items, status: StreamDiscoveryPageStatus.complete,
      loadSeries: (abort) {
        unawaited(abort.then((_) => aborted = true));
        return held.future;
      },
    );
    await t.pumpWidget(page(key, discoveryIndexLocation('Show', null)));
    await t.pump();
    await t.tap(find.text('在线搜索'));
    await t.pumpAndSettle();
    expect(find.text('Online 11'), findsOneWidget);
    await t.tap(find.text('仅本地'));
    await t.pump();
    expect(aborted, isTrue);
    held.complete(_results(42, count: 1).items);
    await t.pumpAndSettle();
    expect(find.text('Local Show'), findsOneWidget);
    expect(find.text('Online 11'), findsNothing);
    await t.tap(find.text('在线目录'));
    await t.pumpAndSettle();
    expect(find.text('Online 11'), findsOneWidget);
    expect(find.text('Online 42'), findsNothing);
    expect(requests, hasLength(1));
  });

  test('one verified season resumes with detail alternatives, ambiguous identities stay apart', () {
    final now = DateTime.utc(2026);
    const subject = BangumiSubjectCandidate(id: 42, name: 'Show 第2季', nameCn: '');
    SourceItemRef source(int season) => SourceItemRef(
      endpointId: 'local', providerItemId: 'clip-$season', kind: MediaSourceKind.localFile,
      seriesCanonicalId: 'work', episodeKey: 's${season}e1', locator: '/isolated/$season.mkv',
    );
    WorkspaceHistoryRow row(int season) => (
      rowKey: 'event-$season', workId: 'work', season: season,
      episodeKey: 's${season}e1', episodeNumber: 1, online: false, locator: source(season).locator,
      sources: [source(season)], revision: 1, sourceRevision: 'v1', title: 'Show',
      detail: 'Season $season', rawQuery: 'Show', at: now, positionMs: 31000,
      durationMs: 120000, completed: false, disabledReason: null,
      open: () async => fail('projection dispatched a row'),
    );
    WorkspaceSeriesCardModel card(int seasons) => WorkspaceSeriesCardModel(
      canonicalId: 'work', title: 'Show', episodeCount: 1, seasonCount: seasons,
      matchStatus: WorkspaceMatchStatus.manual,
      discoverySubject: subject,
      action: SeriesPlaybackActionResolver.resolve(
        resolvedSeriesId: 'work',
        episodes: [
          LibraryEpisodeRecord(
            seriesCanonicalId: 'work', episodeKey: 's2e1', title: 'Show',
            updatedAt: now, seasonNumber: 2, episodeNumber: 1,
          ),
        ],
        sources: [source(2)],
        selection: SourceSelectionPolicy(identity: IdentityResolutionEngine(const [])),
      ),
    );
    final raw = projectSearchResults(
      query: 'Show', entries: const [_series],
      history: historySections([row(1), row(2)], now: now),
      online: (query: 'Show', generation: 0, items: [subject]),
    );
    final full = seriesSearchRows(raw, [card(1)], localOnly: false);
    expect(full.single.history!.season, 2);
    expect(full.single.alternatives.map((x) => x.id.intent), ['details', 'onlineDetails']);
    expect(full.single.subtitle, contains('继续观看'));
    expect(RegExp(r'\d+%').allMatches(full.single.subtitle).map((m) => m.group(0)), ['25%']);
    expect(raw.where((x) => x.history != null), hasLength(2));
    expect(comprehensiveSearchRows(raw, full, 'Show').where((x) => x.history != null),
        hasLength(2));
    final local = seriesSearchRows(raw, [card(1)], localOnly: true);
    expect(local.single.alternatives.single.entry, same(_series));
    for (final cards in [[card(2)], [card(1), card(1)]]) {
      final split = seriesSearchRows(raw, cards, localOnly: false);
      expect(split, hasLength(2));
      expect(split.every((x) => x.history == null && x.alternatives.isEmpty), isTrue);
    }
  });
}
