import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/index.dart';
import 'package:vela_desktop/src/config/index.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/shell/shell_command_palette_helper.dart';
import 'package:vela_desktop/src/ui/workspace/offline_metadata_notice.dart';
import 'package:vela_desktop/src/ui/workspace/search/search_catalog.dart';
import 'package:vela_desktop/src/ui/workspace/search/workspace_search_page.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery/requests.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_view.dart';

class _Player extends Fake implements VelaPlayerController {
  @override
  bool mediaVisible = false;
}

const season = StreamDiscoverySection.currentSeason;
const calendar = StreamDiscoverySection.calendar;
const search = StreamDiscoverySection.search;
final now = DateTime(2026, 12, 30);

StreamDiscoveryPageRequest request(
  StreamDiscoverySection section, {
  DateTime? date,
  String query = '',
  int page = 0,
  Future<void>? cancel,
}) => StreamDiscoveryPageRequest(
  section: section,
  requestedAt: date ?? now,
  page: page,
  pageSize: 20,
  query: query,
  refresh: false,
  abortTrigger: cancel ?? Completer<void>().future,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late File file;
  late int downloads;
  late int calls;
  late Future<http.Response> Function() reply;
  late BangumiDiscoveryStore store;
  late BangumiDataFallbackClient schedule;

  setUp(() {
    final dir = Directory.systemTemp.createTempSync('vela_fixture_local_');
    file = File.fromUri(dir.uri.resolve('schedule.json'));
    final previous = VelaNetworkSettingsStore.instance;
    VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
      persistToDisk: false,
    );
    calls = downloads = 0;
    reply = () async => throw http.ClientException('unavailable');
    schedule = BangumiDataFallbackClient(
      cache: file,
      bundled: true,
      download: () async {
        downloads++;
        throw http.ClientException('unavailable');
      },
    );
    store = BangumiDiscoveryStore(
      clock: () => now,
      client: HttpBangumiSearchClient(
        fallback: schedule,
        client: MockClient((_) async {
          calls++;
          return reply();
        }),
      ),
    );
    addTearDown(() {
      store.client.close();
      VelaNetworkSettingsStore.instance = previous;
      dir.deleteSync(recursive: true);
    });
  });

  http.Response remote(int first) => http.Response(
    jsonEncode({
      'total': 80,
      'data': [
        for (var i = first; i < first + 20; i++)
          {'id': i, 'type': 2, 'name': 'Online $i', 'eps': 9},
      ],
    }),
    200,
  );

  test('cancelled refresh cannot turn a remote continuation into local paging', () async {
    final state = SectionState();
    final load = store.searchLoader();
    Future<void> run({bool more = false, bool refresh = false}) => state.submitIndex(
      keyword: '', more: more, refresh: refresh, loader: load, current: () => true, publish: () {},
    );
    reply = () async => remote(900001);
    await run();
    expect(state.items.first.id, 900001);
    final started = Completer<void>();
    final held = Completer<http.Response>();
    reply = () {
      if (!started.isCompleted) started.complete();
      return held.future;
    };
    final pending = run(refresh: true);
    await started.future;
    final preview = state.items.first.id;
    state.revoke();
    await pending;
    held.complete(remote(900081));
    await Future<void>.delayed(Duration.zero);
    expect(preview, 900001);
    expect(state.localCaption, isNull);
    expect(state.items.first.id, 900001);
    reply = () async => remote(900021);
    await run(more: true);
    expect(state.items.last.id, 900040);
  });

  test('replacing a local index prevents a cross-revision append', () async {
    final state = SectionState();
    final load = store.searchLoader();
    Future<void> run({bool more = false}) => state.submitIndex(
      keyword: '', more: more, refresh: !more, loader: load, current: () => true, publish: () {},
    );
    await run();
    final first = state.items;
    expect(first, hasLength(20));
    expect(state.localCaption, isNotNull);
    schedule.replaceOfflineEvidence(identityVersion: 42);
    await run(more: true);
    expect(state.items, same(first));
    expect(state.notice, isNotNull);
    expect(state.nextPage, 1);
    expect(state.retryMore, isFalse);
    await run();
    await run(more: true);
    expect(state.items, hasLength(40));
    expect(state.nextPage, 2);
  });

  test('online page two never borrows an unrelated local offset', () async {
    final state = SectionState();
    final requests = <StreamDiscoveryPageRequest>[];
    final results = <StreamDiscoveryPageResult>[];
    final load = store.searchLoader();
    Future<void> run({bool more = true, bool retry = false}) => state.submitIndex(
      keyword: '',
      more: more,
      refresh: retry,
      loader: (request) async {
        requests.add(request);
        final page = await load(request);
        results.add(page);
        return page;
      },
      current: () => true,
      publish: () {},
    );
    reply = () async => remote(900001);
    await run(more: false);
    expect(state.localCaption, isNull);
    expect(state.items.first.id, 900001);
    expect(state.hasMore, isTrue);
    reply = () async => throw http.ClientException('unavailable');
    await run();
    expect(requests.last.offset, 20);
    expect(results.last.localCaption, isNotNull);
    expect(results.last.hasMore, isTrue);
    expect(results.last.offline, isTrue);
    expect(results.last.items.first.id, lessThan(900001));
    expect(state.items, hasLength(20));
    expect(state.items.last.id, 900020);
    expect(state.localCaption, isNull);
    expect(state.nextPage, 1);
    expect(state.notice, isNotNull);
    expect(state.retryMore, isTrue);
    reply = () async => remote(900021);
    await run(retry: true);
    expect(requests.map((r) => r.offset), [0, 20, 20]);
    expect(requests.last.refresh, isTrue);
    expect(state.items.map((item) => item.id), [for (var i = 900001; i <= 900040; i++) i]);
    expect(state.notice, isNull);
    expect(state.nextPage, 2);
    reply = () async => remote(900041);
    await run();
    expect(requests.last.offset, 40);
    expect(state.items.last.id, 900060);
  });

  test('local continuation survives recovery until an explicit page zero refresh', () async {
    final state = SectionState();
    final load = store.searchLoader();
    Future<void> run({bool more = true, bool refresh = false}) => state.submitIndex(
      keyword: '',
      more: more,
      refresh: refresh,
      loader: load,
      current: () => true,
      publish: () {},
    );
    await run(more: false);
    expect(state.localCaption, isNotNull);
    expect(state.items, hasLength(20));
    final initial = state.items.map((item) => item.id).toList();
    final outageCalls = calls;
    expect(outageCalls, greaterThan(0));
    reply = () async => remote(900021);
    for (final offset in [20, 40]) {
      final expected = await store.localDiscovery(offset: offset, fallback: schedule);
      final ids = expected!.page!.items.map((item) => item.id);
      expect(ids, hasLength(20));
      await run();
      expect(state.items.skip(offset).map((item) => item.id), ids);
      expect(state.items.take(20).map((item) => item.id), initial);
      expect(state.localCaption, isNotNull);
      expect(state.notice, isNull);
      expect(calls, outageCalls);
    }
    reply = () async => remote(900001);
    await run(more: false, refresh: true);
    expect(calls, greaterThan(outageCalls));
    expect(state.items, hasLength(20));
    expect(state.items.first.id, 900001);
    expect(state.localCaption, isNull);
    expect(state.offline, isFalse);
    expect(state.nextPage, 1);
  });

  test('cold dual failure leaves real paged season results and no invented ranking', () async {
    final load = store.currentSeasonLoader(fallback: schedule);
    final first = await load(request(season));
    expect(first.items.first.id, 622288);
    expect(first.items, hasLength(20));
    expect(first.hasMore, isTrue);
    expect(first.offline, isTrue);
    final next = await load(request(season, page: 1));
    expect(next.items, hasLength(20));
    expect(
      first.items
          .map((e) => e.id)
          .toSet()
          .intersection(next.items.map((e) => e.id).toSet()),
      isEmpty,
    );
    final empty = await load(request(season, date: DateTime(2026, 8)));
    expect(empty.items, isEmpty);
    final popular = await store.popularLoader()(
      request(StreamDiscoverySection.popular),
    );
    expect(popular.items, isEmpty);
    expect(calls, greaterThan(0));
    expect(downloads, greaterThan(0));
    expect(file.existsSync(), isFalse);
  });

  test(
    'public schedule respects the current civil week and a year boundary',
    () async {
      final load = store.calendarLoader(fallback: schedule);
      final result = await load(request(calendar));
      final expected = (await store.localDiscovery(week: now))!.calendar!;
      expect(result.week!.start, DateTime(2026, 12, 28));
      expect(
        result.calendarDays.map((d) => d.weekdayId),
        expected.days.map((d) => d.weekdayId),
      );
      expect(
        result.calendarDays.expand((d) => d.items).map((s) => s.id),
        expected.days.expand((d) => d.items).map((s) => s.id),
      );
      expect(result.calendarDays, isNotEmpty);
      final outside = await load(
        request(calendar, date: DateTime(2026, 5, 10)),
      );
      expect(outside.calendarDays, isEmpty);
    },
  );

  test(
    'explicit cancellation before lookup makes no outbound request',
    () async {
      final cancel = Completer<void>()..complete();
      final result = await store.currentSeasonLoader(fallback: schedule)(
        request(season, cancel: cancel.future),
      );
      expect(result.status, StreamDiscoveryPageStatus.cancelled);
      expect(calls, 0);
      expect(downloads, 0);
    },
  );

  test('raw empty first season page is invalid upstream and keeps the local quarter', () async {
    reply = () async =>
        http.Response(jsonEncode({'data': <Object?>[], 'total': 0}), 200);
    final result = await store.currentSeasonLoader(fallback: schedule)(
      request(season),
    );
    expect(result.status, StreamDiscoveryPageStatus.complete);
    expect(result.offline, isTrue);
    expect(result.items, hasLength(20));
    expect(result.localCaption, contains('2026-12-25'));
  });

  test(
    'valid remote empty response supersedes the preview without CDN recovery',
    () async {
      reply = () async => http.Response(
        jsonEncode({
          'data': [
            {'id': 1, 'type': 2, 'name': 'Filtered', 'eps': 0},
          ],
          'total': 1,
        }),
        200,
      );
      final result = await store.currentSeasonLoader(fallback: schedule)(
        request(season),
      );
      expect(result.status, StreamDiscoveryPageStatus.complete);
      expect(result.items, isEmpty);
      expect(result.offline, isFalse);
      expect(downloads, 0);
    },
  );

  test(
    'search with zero raw rows is valid and cannot turn into an offline outage',
    () async {
      reply = () async =>
          http.Response(jsonEncode({'data': <Object?>[], 'total': 0}), 200);
      final result = await store.searchLoader()(
        request(search, query: '转生就是剑 第二季'),
      );
      expect(result.status, StreamDiscoveryPageStatus.complete);
      expect(result.items, isEmpty);
      expect(result.offline, isFalse);
      expect(downloads, 0);
    },
  );

  test(
    'custom metadata origin cannot borrow the official schedule or launch CDN',
    () async {
      final network = VelaNetworkSettingsStore.instance;
      await network.update(
        network.value.copyWith(bangumiBaseUrl: 'https://catalog.example.test'),
      );
      final result = await store.currentSeasonLoader(fallback: schedule)(
        request(season),
      );
      expect(result.localCaption, isNull);
      expect(result.items, isEmpty);
      expect(downloads, 0);
    },
  );

  test(
    'store invalidation rejects a late success for a prior snapshot',
    () async {
      final gate = Completer<http.Response>();
      final started = Completer<void>();
      reply = () {
        if (!started.isCompleted) started.complete();
        return gate.future;
      };
      final pending = store.currentSeasonLoader(fallback: schedule)(
        request(season),
      );
      await started.future;
      store.clearMemoryCache();
      gate.complete(
        http.Response(
          jsonEncode({
            'total': 1,
            'data': [
              {'id': 91, 'type': 2, 'name': 'Old snapshot', 'eps': 9},
            ],
          }),
          200,
        ),
      );
      final retired = await pending;
      expect(retired.status, StreamDiscoveryPageStatus.cancelled);
      expect(retired.items, isEmpty);
      expect(downloads, 0);
    },
  );

  test('local preview is committed before the first HTTP call and expires with the request', () async {
    var previews = 0;
    final stop = Completer<void>();
    reply = () async {
      expect(previews, 1);
      return http.Response('', 503);
    };
    final result = await store.currentSeasonLoader(fallback: schedule)(
      StreamDiscoveryPageRequest(
        section: season,
        requestedAt: now,
        page: 0,
        pageSize: 20,
        query: '',
        refresh: false,
        abortTrigger: stop.future,
        onLocal: (page) {
          expect(calls, 0);
          expect(page.items.first.id, 622288);
          expect(page.localCaption, contains('2026-12-25'));
          previews++;
        },
      ),
    );
    expect(previews, 1);
    expect(calls, greaterThan(0));
    expect(result.offline, isTrue);
    stop.complete();
    await Future<void>.delayed(Duration.zero);
    schedule.replaceOfflineEvidence(identityVersion: 2);
    await Future<void>.delayed(Duration.zero);
    expect(previews, 1);
  });

  testWidgets(
    'local-only full-page search consumes offline index aliases with no dispatch',
    (t) async {
      final snapshot = (await t.runAsync(schedule.offlineSnapshot))!;
      var rules = 0;
      final subjects = <int>[];
      final session = OfflineSession(
        key: 'no-media',
        chain: MetadataChain({}),
        snapshot: () =>
            (progress: Duration.zero, manualTitle: null, cached: null),
        commit: (_) => fail('read only'),
        queue: () => const PlaybackQueue.empty(),
        calendar: () => [],
        searchSource: (_) => [],
        searchIndex: (q) => [
          for (final match in snapshot.catalog.index.lookup(q))
            MediaItem(
              id: match.id.toString(),
              providerId: 'bangumi-data',
              kind: MediaSourceKind.communityExtension,
              displayTitle: match.title,
              locator: '',
            ),
        ],
        open: (_) => fail('playback'),
        startDanmaku: (_) => fail('danmaku'),
      );
      final actions = ShellSearchActions(
        controller: _Player(),
        openSeries: (_) async => fail('library'),
        openSource: (_) async => fail('source'),
        openSettings: (_, _) => fail('settings'),
        openSubject: (s) => subjects.add(s.id),
        openDiscoveryTab: () => fail('discovery'),
        openOnlineSourcesSegment: () => fail('rules'),
        loadSearch: store.searchLoader(),
        searchSources: (_, _) async {
          rules++;
        },
      );
      addTearDown(actions.dispose);
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: OfflineMetadataScope(
              workId: '',
              session: session,
              onOpenItem: (_) => fail('wrong action'),
              child: WorkspaceSearchPage(
                actions: actions,
                entries: const [],
                version: 1,
                isCurrent: () => true,
                onClose: () {},
              ),
            ),
          ),
        ),
      );
      await t.enterText(find.byType(TextField), '转生就是剑 第二季');
      await t.pumpAndSettle();
      await t.tap(find.text('番剧'));
      await t.pumpAndSettle();
      await t.tap(find.text('仅本地'));
      await t.pumpAndSettle();
      final title = snapshot.catalog.index.lookup('转生就是剑 第二季').single.title;
      expect(find.text(title), findsWidgets);
      expect([rules, calls, downloads], [0, 0, 0]);
      expect(subjects, isEmpty);
      await t.tap(find.text(title).last);
      await t.pumpAndSettle();
      expect(subjects, [412008]);
      expect([rules, calls, downloads], [0, 0, 0]);
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'pending primary does not block offline alias hits or import and detail actions',
    (t) async {
      await t.binding.setSurfaceSize(const Size(1260, 990));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final held = Completer<http.Response>();
      reply = () => held.future;
      final opened = <int>[];
      var imports = 0;
      await t.pumpWidget(
        MaterialApp(
          home: VelaAppearanceScope(
            tokens: VelaVisualTokens.fromPreferences(
              const AppearancePreferences(reduceMotion: true),
            ),
            child: Scaffold(
              body: StreamDiscoveryView(
                initialSection: search,
                loadSearch: store.searchLoader(),
                onOpenSubject: (s) => opened.add(s.id),
                onManageSources: () => imports++,
              ),
            ),
          ),
        ),
      );
      final field = find.byKey(const ValueKey('stream-discovery-search-field'));
      await t.enterText(field, '转生就是剑 第二季');
      await t.pump();
      expect(calls, 0);
      await t.tap(find.byKey(const ValueKey('stream-discovery-search-submit')));
      for (var i = 0; i < 30 && calls == 0; i++) {
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await t.pump(const Duration(milliseconds: 20));
      }
      await t.pump(const Duration(milliseconds: 350));
      final state = t
          .state<DiscoveryRequestState>(find.byType(StreamDiscoveryView))
          .sections[search]!;
      expect(calls, greaterThan(0));
      expect(state.busy, isTrue);
      expect(state.items.map((s) => s.id), [412008]);
      expect(find.textContaining('本地资料'), findsWidgets);
      expect(find.textContaining('2026-12-25'), findsWidgets);
      await t.tap(find.text('转生成为魔剑 第二季').first);
      await t.pump();
      expect(opened, [412008]);
      expect(
        find.byKey(const ValueKey('stream-discovery-manage-sources')),
        findsNothing,
      );
      await t.tap(find.text('导入来源'));
      await t.pump();
      expect(imports, 1);
      held.complete(http.Response('', 503));
      await t.pump(const Duration(milliseconds: 400));
      expect(state.items.single.id, 412008);
      expect(downloads, 0);
      await t.pumpWidget(const SizedBox());
    },
  );

  test('429 stays visible with the local cursor and does not trigger a CDN request', () async {
    final state = SectionState();
    reply = () async => http.Response('', 429);
    Future<void> submit(bool more) => state.submitIndex(
      keyword: '', more: more, loader: store.searchLoader(), current: () => true, publish: () {},
    );
    await submit(false);
    expect(state.items, hasLength(20));
    expect(state.localCaption, contains('请求频率受限'));
    expect(state.hasMore, isTrue);
    expect(state.notice, isNull, reason: 'the retry button must not displace the next page');
    await submit(true);
    expect(state.nextPage, 2);
    expect(state.items.map((s) => s.id).toSet(), hasLength(40));
    expect(downloads, 0);
    state.revoke();
  });
}
