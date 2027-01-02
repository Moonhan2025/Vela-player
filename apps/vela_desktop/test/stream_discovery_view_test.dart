import 'dart:async';

import 'package:vela_desktop/src/quality/network_settings.dart';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_view.dart';

final _tokens = VelaVisualTokens.fromPreferences(
  const AppearancePreferences(reduceMotion: true),
);

Widget _host(Widget child) => MaterialApp(
      theme: ThemeData(useMaterial3: true),
      home: VelaAppearanceScope(
        tokens: _tokens,
        child: Scaffold(body: child),
      ),
    );

BangumiSubjectCandidate _subject(
  int id, {
  String name = 'Title',
  String nameCn = '',
  List<String> aliases = const <String>[],
  int? episodeCount,
}) =>
    BangumiSubjectCandidate(
      id: id,
      name: name,
      nameCn: nameCn,
      aliases: aliases,
      episodeCount: episodeCount,
    );

StreamDiscoveryPageResult _result(
  List<BangumiSubjectCandidate> items, {
  StreamDiscoveryPageStatus status = StreamDiscoveryPageStatus.complete,
  bool hasMore = false,
  bool stale = false,
  bool offline = false,
  List<StreamDiscoveryCalendarDay> days = const <StreamDiscoveryCalendarDay>[],
  String? message,
}) =>
    StreamDiscoveryPageResult(
      items: items,
      status: status,
      hasMore: hasMore,
      stale: stale,
      offline: offline,
      calendarDays: days,
      message: message,
    );

Finder _tab(StreamDiscoverySection section) =>
    find.byKey(ValueKey<String>('stream-discovery-tab-${section.name}'));

Finder _subjectKey(StreamDiscoverySection section, int id) => find.byKey(
      ValueKey<String>('stream-discovery-subject-${section.name}-$id'),
    );

Finder _favoriteKey(StreamDiscoverySection section, int id) => find.byKey(
      ValueKey<String>('stream-discovery-favorite-${section.name}-$id'),
    );

Finder _refreshKey(StreamDiscoverySection section) =>
    find.byKey(ValueKey<String>('stream-discovery-refresh-${section.name}'));

Finder _cancelKey(StreamDiscoverySection section) =>
    find.byKey(ValueKey<String>('stream-discovery-cancel-${section.name}'));

Finder _retryKey(StreamDiscoverySection section) =>
    find.byKey(ValueKey<String>('stream-discovery-retry-${section.name}'));

Finder _moreKey(StreamDiscoverySection section) =>
    find.byKey(ValueKey<String>('stream-discovery-more-${section.name}'));

const _searchField = ValueKey<String>('stream-discovery-search-field');
const _searchSubmit = ValueKey<String>('stream-discovery-search-submit');

bool _before(WidgetTester tester, Finder first, Finder second) {
  final a = tester.getTopLeft(first);
  final b = tester.getTopLeft(second);
  return a.dy < b.dy || (a.dy == b.dy && a.dx < b.dx);
}

Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  expect(finder, findsOneWidget);
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  final center = tester.getCenter(finder);
  final screen = tester.getRect(find.byType(Scaffold));
  expect(center.dx, inInclusiveRange(screen.left, screen.right));
  expect(center.dy, inInclusiveRange(screen.top, screen.bottom));
  await tester.tap(finder);
}

void main() {
  testWidgets('network revision aborts old requests and reloads visited tabs', (
    tester,
  ) async {
    final old = VelaNetworkSettingsStore.instance;
    addTearDown(() => VelaNetworkSettingsStore.instance = old);
    final store = VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
      persistToDisk: false,
    );
    final pending = Completer<StreamDiscoveryPageResult>();
    final requests = <StreamDiscoveryPageRequest>[];
    var cancelled = 0;
    Future<StreamDiscoveryPageResult> load(StreamDiscoveryPageRequest r) {
      requests.add(r);
      if (!r.refresh) {
        r.abortTrigger.then((_) => cancelled++);
        return pending.future;
      }
      return Future.value(_result([_subject(42)]));
    }

    await tester.pumpWidget(
      _host(
        StreamDiscoveryView(
          onOpenSubject: (_) {},
          onManageSources: () {},
          onBack: () {},
          hasConfiguredSources: false,
          loadCurrentSeason: load,
          loadPopular: load,
        ),
      ),
    );
    await _tapVisible(tester, _tab(StreamDiscoverySection.popular));
    await store.update(store.value.copyWith(proxyMode: VelaProxyMode.direct));
    await tester.pump();
    expect(cancelled, 2);
    expect(requests.last.refresh, isTrue);
    pending.complete(_result([_subject(1)]));
    await tester.pumpAndSettle();
    expect(_subjectKey(StreamDiscoverySection.popular, 42), findsOneWidget);
    await _tapVisible(tester, _tab(StreamDiscoverySection.currentSeason));
    expect(requests.length, 4);
    expect(requests.last.refresh, isTrue);
  });

  testWidgets('shows discovery entries, loads only the active section and routes callbacks',
      (tester) async {
    final requests = <StreamDiscoveryPageRequest>[];
    final opened = <BangumiSubjectCandidate>[];
    var managed = 0;
    var back = 0;
    final view = StreamDiscoveryView(
      onOpenSubject: opened.add,
      onManageSources: () => managed++,
      onBack: () => back++,
      hasConfiguredSources: false,
      loadCurrentSeason: (request) async {
        requests.add(request);
        return _result([_subject(1, name: 'Season', nameCn: '当季作品')]);
      },
      loadCalendar: (request) async {
        requests.add(request);
        return _result(const <BangumiSubjectCandidate>[]);
      },
      loadPopular: (request) async {
        requests.add(request);
        return _result(const <BangumiSubjectCandidate>[]);
      },
      loadFavorites: (request) async {
        requests.add(request);
        return _result(const <BangumiSubjectCandidate>[]);
      },
      loadSearch: (request) async {
        requests.add(request);
        return _result(const <BangumiSubjectCandidate>[]);
      },
    );
    await tester.pumpWidget(_host(view));
    await tester.pumpAndSettle();

    expect(requests.map((r) => r.section), [StreamDiscoverySection.currentSeason]);
    expect(requests.single.page, 0);
    expect(requests.single.query, isEmpty);

    expect(find.text('发现'), findsOneWidget);
    expect(find.byKey(const ValueKey('stream-discovery-back')), findsOneWidget);
    expect(find.byKey(const ValueKey('stream-discovery-manage-sources')), findsNothing);
    expect(find.text('添加播放来源'), findsNothing);
    expect(find.byKey(const ValueKey('stream-discovery-no-sources-banner')), findsOneWidget);
    expect(find.text('还没添加播放来源，可先浏览和追番。'), findsOneWidget);
    for (final section in StreamDiscoverySection.values) {
      expect(_tab(section), findsOneWidget);
    }
    expect(_subjectKey(StreamDiscoverySection.currentSeason, 1), findsOneWidget);
    expect(opened, isEmpty);

    await tester.tap(find.text('导入来源'));
    await tester.pump();
    expect(managed, 1);
    await tester.tap(find.byKey(const ValueKey('stream-discovery-back')));
    await tester.pump();
    expect(back, 1);

    await _tapVisible(tester, _subjectKey(StreamDiscoverySection.currentSeason, 1));
    await tester.pump();
    expect(opened.map((s) => s.id), [1]);
  });

  testWidgets('clicking a subject opens that exact candidate and favorite toggles separately',
      (tester) async {
    final opened = <BangumiSubjectCandidate>[];
    final favorited = <BangumiSubjectCandidate>[];
    final view = StreamDiscoveryView(
      onOpenSubject: opened.add,
      onManageSources: () {},
      onBack: () {},
      onToggleFavorite: favorited.add,
      loadCurrentSeason: (_) async => _result([
        _subject(1, nameCn: '第一作'),
        _subject(2, nameCn: '第二作'),
      ]),
    );
    await tester.pumpWidget(_host(view));
    await tester.pumpAndSettle();
    expect(opened, isEmpty);

    await _tapVisible(tester, _subjectKey(StreamDiscoverySection.currentSeason, 2));
    await tester.pump();
    expect(opened.map((s) => s.id), [2]);

    await _tapVisible(tester, _favoriteKey(StreamDiscoverySection.currentSeason, 1));
    await tester.pump();
    expect(favorited.map((s) => s.id), [1]);
    expect(opened.map((s) => s.id), [2]);
    expect(
      find.descendant(
        of: _favoriteKey(StreamDiscoverySection.currentSeason, 1),
        matching: find.byIcon(Icons.favorite_rounded),
      ),
      findsOneWidget,
    );
  });

  testWidgets('cancel aborts in-flight loading and ignores a late result', (tester) async {
    final requests = <StreamDiscoveryPageRequest>[];
    final completers = <Completer<StreamDiscoveryPageResult>>[];
    final view = StreamDiscoveryView(
      onOpenSubject: (_) {},
      onManageSources: () {},
      onBack: () {},
      loadCurrentSeason: (request) {
        requests.add(request);
        final completer = Completer<StreamDiscoveryPageResult>();
        completers.add(completer);
        return completer.future;
      },
    );
    await tester.pumpWidget(_host(view));
    await tester.pump();
    expect(requests, hasLength(1));
    expect(_cancelKey(StreamDiscoverySection.currentSeason), findsOneWidget);

    var aborted = false;
    unawaited(requests.single.abortTrigger.then<void>((_) {
      aborted = true;
    }));
    await tester.tap(_cancelKey(StreamDiscoverySection.currentSeason));
    await tester.pump();
    expect(aborted, isTrue);
    expect(find.textContaining('已取消加载'), findsOneWidget);
    expect(_retryKey(StreamDiscoverySection.currentSeason), findsOneWidget);

    completers.first.complete(_result([_subject(9, nameCn: '迟到作品')]));
    await tester.pump();
    await tester.pump();
    expect(_subjectKey(StreamDiscoverySection.currentSeason, 9), findsNothing);

    await tester.tap(_retryKey(StreamDiscoverySection.currentSeason));
    await tester.pump();
    expect(requests, hasLength(2));
    completers.last.complete(_result([_subject(10, nameCn: '重试成功')]));
    await tester.pumpAndSettle();
    expect(find.text('重试成功'), findsOneWidget);
    expect(find.textContaining('已取消加载'), findsNothing);
  });

  testWidgets('refresh failure keeps old items and retry replaces them', (tester) async {
    final requests = <StreamDiscoveryPageRequest>[];
    var call = 0;
    final view = StreamDiscoveryView(
      onOpenSubject: (_) {},
      onManageSources: () {},
      onBack: () {},
      loadCurrentSeason: (request) async {
        requests.add(request);
        call++;
        if (call == 1) return _result([_subject(1, nameCn: '旧作品')]);
        if (call == 2) {
          return _result(
            const <BangumiSubjectCandidate>[],
            status: StreamDiscoveryPageStatus.failed,
            message: '刷新失败',
          );
        }
        return _result([_subject(2, nameCn: '新作品')]);
      },
    );
    await tester.pumpWidget(_host(view));
    await tester.pumpAndSettle();
    expect(find.text('旧作品'), findsOneWidget);

    await tester.tap(_refreshKey(StreamDiscoverySection.currentSeason));
    await tester.pump();
    await tester.pump();
    expect(requests.last.refresh, isTrue);
    expect(find.text('旧作品'), findsOneWidget);
    expect(find.text('刷新失败'), findsOneWidget);
    expect(_retryKey(StreamDiscoverySection.currentSeason), findsOneWidget);

    await tester.tap(_retryKey(StreamDiscoverySection.currentSeason));
    await tester.pumpAndSettle();
    expect(find.text('新作品'), findsOneWidget);
    expect(find.text('旧作品'), findsNothing);
    expect(find.text('刷新失败'), findsNothing);
  });

  testWidgets('initial failure shows retry and recovers', (tester) async {
    var call = 0;
    final view = StreamDiscoveryView(
      onOpenSubject: (_) {},
      onManageSources: () {},
      onBack: () {},
      loadCurrentSeason: (_) async {
        call++;
        if (call == 1) {
          return _result(
            const <BangumiSubjectCandidate>[],
            status: StreamDiscoveryPageStatus.failed,
          );
        }
        return _result([_subject(5, nameCn: '恢复作品')]);
      },
    );
    await tester.pumpWidget(_host(view));
    await tester.pumpAndSettle();
    expect(find.textContaining('加载失败'), findsOneWidget);
    expect(_retryKey(StreamDiscoverySection.currentSeason), findsOneWidget);

    await tester.tap(_retryKey(StreamDiscoverySection.currentSeason));
    await tester.pumpAndSettle();
    expect(find.text('恢复作品'), findsOneWidget);
  });

  testWidgets('loads more pages until the last page and shows the end', (tester) async {
    final requests = <StreamDiscoveryPageRequest>[];
    final view = StreamDiscoveryView(
      onOpenSubject: (_) {},
      onManageSources: () {},
      onBack: () {},
      loadCurrentSeason: (request) async {
        requests.add(request);
        if (request.page == 0) {
          return _result([_subject(1, nameCn: '第一页')], hasMore: true);
        }
        return _result([_subject(2, nameCn: '第二页')], hasMore: false);
      },
    );
    await tester.pumpWidget(_host(view));
    await tester.pumpAndSettle();
    expect(find.text('第一页'), findsOneWidget);
    await tester.ensureVisible(find.byKey(
      const ValueKey('stream-discovery-more-currentSeason'), skipOffstage: false,
    ));
    await tester.pumpAndSettle();
    expect(_moreKey(StreamDiscoverySection.currentSeason), findsOneWidget);
    expect(find.text('已加载全部'), findsNothing);

    await _tapVisible(tester, _moreKey(StreamDiscoverySection.currentSeason));
    await tester.pumpAndSettle();
    expect(requests.map((r) => r.page), [0, 1]);
    expect(find.text('第一页'), findsOneWidget);
    expect(find.text('第二页'), findsOneWidget);
    expect(_moreKey(StreamDiscoverySection.currentSeason), findsNothing);
    expect(find.text('已加载全部'), findsOneWidget);
  });

  testWidgets('offline expired cache stays readable and can refresh', (tester) async {
    var call = 0;
    final view = StreamDiscoveryView(
      onOpenSubject: (_) {},
      onManageSources: () {},
      onBack: () {},
      loadCurrentSeason: (_) async {
        call++;
        if (call == 1) {
          return _result(
            [_subject(1, nameCn: '缓存作品')],
            stale: true,
            offline: true,
          );
        }
        return _result([_subject(2, nameCn: '刷新作品')]);
      },
    );
    await tester.pumpWidget(_host(view));
    await tester.pumpAndSettle();
    expect(find.text('缓存作品'), findsOneWidget);
    expect(find.byKey(const ValueKey('stream-discovery-stale-currentSeason')), findsOneWidget);
    expect(find.textContaining('离线'), findsWidgets);
    expect(find.textContaining('过期'), findsWidgets);

    await tester.tap(_refreshKey(StreamDiscoverySection.currentSeason));
    await tester.pumpAndSettle();
    expect(find.text('刷新作品'), findsOneWidget);
    expect(find.text('缓存作品'), findsNothing);
    expect(find.byKey(const ValueKey('stream-discovery-stale-currentSeason')), findsNothing);
  });

  testWidgets('calendar loads on demand, groups by day and opens the exact subject', (tester) async {
    final requests = <StreamDiscoveryPageRequest>[];
    final opened = <BangumiSubjectCandidate>[];
    final view = StreamDiscoveryView(
      onOpenSubject: opened.add,
      onManageSources: () {},
      onBack: () {},
      loadCurrentSeason: (request) async {
        requests.add(request);
        return _result([_subject(1, nameCn: '当季')]);
      },
      loadCalendar: (request) async {
        requests.add(request);
        return _result(
          const <BangumiSubjectCandidate>[],
          days: [
            StreamDiscoveryCalendarDay(
              label: '星期一',
              items: [_subject(10, nameCn: '周一作品')],
            ),
            StreamDiscoveryCalendarDay(
              label: '星期三',
              subtitle: '10月1日',
              items: [_subject(11, nameCn: '周三作品')],
            ),
            const StreamDiscoveryCalendarDay(label: '星期日', items: []),
          ],
        );
      },
    );
    await tester.pumpWidget(_host(view));
    await tester.pumpAndSettle();
    expect(requests.map((r) => r.section), [StreamDiscoverySection.currentSeason]);

    await tester.tap(_tab(StreamDiscoverySection.calendar));
    await tester.pumpAndSettle();
    expect(requests.map((r) => r.section),
        [StreamDiscoverySection.currentSeason, StreamDiscoverySection.calendar]);
    expect(find.text('星期一'), findsOneWidget);
    expect(find.text('星期三'), findsOneWidget);
    expect(find.text('热度优先'), findsOneWidget);
    expect(find.text('评分优先'), findsOneWidget);
    expect(opened, isEmpty);

    await tester.tap(find.byKey(const ValueKey<String>('stream-calendar-day-0')));
    await tester.pumpAndSettle();
    expect(find.text('周一作品'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('stream-calendar-day-1')));
    await tester.pumpAndSettle();
    expect(find.text('周三作品'), findsOneWidget);

    await _tapVisible(
      tester,
      find.byKey(const ValueKey<String>('stream-calendar-card-11')),
    );
    await tester.pump();
    expect(opened.map((s) => s.id), [11]);

    await tester.tap(find.byKey(const ValueKey<String>('stream-calendar-day-2')));
    await tester.pumpAndSettle();
    expect(find.text('当天暂无更新'), findsOneWidget);

    await tester.tap(_tab(StreamDiscoverySection.currentSeason));
    await tester.pumpAndSettle();
    expect(requests, hasLength(2));
  });

  testWidgets('search prioritizes Chinese, Japanese, aliases and explicit season or movie',
      (tester) async {
    final requests = <StreamDiscoveryPageRequest>[];
    StreamDiscoveryPageResult reply(String query) {
      switch (query) {
        case '葬送的芙莉':
          return _result([
            _subject(10, name: 'Other', nameCn: '别的作品', aliases: ['葬送的芙莉莲']),
            _subject(11, name: '葬送のフリーレン', nameCn: '葬送的芙莉莲'),
          ]);
        case 'フリーレン':
          return _result([
            _subject(13, name: 'Other', nameCn: '别的'),
            _subject(14, name: '葬送のフリーレン', nameCn: '葬送的芙莉莲'),
          ]);
        case 'Sousou no Frieren 第二季':
          return _result([
            _subject(20, name: 'Sousou no Frieren', nameCn: '葬送的芙莉莲'),
            _subject(21, name: 'Sousou no Frieren 2nd Season', nameCn: '葬送的芙莉莲 第二季'),
          ]);
        case 'Fate 剧场版':
          return _result([
            _subject(30, name: 'Fate/Zero', nameCn: '命运之夜前传'),
            _subject(
              31,
              name: "Fate/stay night [Heaven's Feel]",
              nameCn: '命运之夜 剧场版',
              aliases: ['Fate 剧场版'],
            ),
          ]);
      }
      return _result(const <BangumiSubjectCandidate>[]);
    }

    final view = StreamDiscoveryView(
      initialSection: StreamDiscoverySection.search,
      onOpenSubject: (_) {},
      onManageSources: () {},
      onBack: () {},
      loadSearch: (request) async {
        requests.add(request);
        return reply(request.query);
      },
    );
    await tester.pumpWidget(_host(view));
    await tester.pump();
    expect(requests, isEmpty);

    Future<void> runSearch(String query) async {
      await tester.enterText(find.byKey(_searchField), query);
      await tester.tap(find.byKey(_searchSubmit));
      await tester.pumpAndSettle();
      expect(requests.last.section, StreamDiscoverySection.search);
      expect(requests.last.page, 0);
      expect(requests.last.query, query);
    }

    await runSearch('葬送的芙莉');
    expect(_before(tester, _subjectKey(StreamDiscoverySection.search, 11),
        _subjectKey(StreamDiscoverySection.search, 10)), isTrue);

    await runSearch('フリーレン');
    expect(_before(tester, _subjectKey(StreamDiscoverySection.search, 14),
        _subjectKey(StreamDiscoverySection.search, 13)), isTrue);

    await runSearch('Sousou no Frieren 第二季');
    expect(_before(tester, _subjectKey(StreamDiscoverySection.search, 21),
        _subjectKey(StreamDiscoverySection.search, 20)), isTrue);

    await runSearch('Fate 剧场版');
    expect(_before(tester, _subjectKey(StreamDiscoverySection.search, 31),
        _subjectKey(StreamDiscoverySection.search, 30)), isTrue);
  });

  testWidgets('broad search shows series gateways and standalone works without merging or auto opening',
      (tester) async {
    final opened = <BangumiSubjectCandidate>[];
    final view = StreamDiscoveryView(
      initialSection: StreamDiscoverySection.search,
      onOpenSubject: opened.add,
      onManageSources: () {},
      onBack: () {},
      loadSearch: (_) async => _result([
        _subject(40, name: 'Fate/Zero', nameCn: '命运之夜前传'),
        _subject(41, name: 'Fate/stay night', nameCn: '命运之夜'),
        _subject(42, name: '卫宫家今天的饭', nameCn: '卫宫家今天的饭', aliases: ['Fate 同人']),
        _subject(43, name: 'Fate/strange Fake', nameCn: '命运-奇异赝品'),
      ]),
    );
    await tester.pumpWidget(_host(view));
    await tester.pump();
    await tester.enterText(find.byKey(_searchField), 'Fate');
    await tester.tap(find.byKey(_searchSubmit));
    await tester.pumpAndSettle();

    expect(opened, isEmpty);
    expect(find.textContaining('系列入口'), findsWidgets);
    Future<void> show(int id) async {
      await tester.ensureVisible(find.byKey(
        ValueKey('stream-discovery-subject-search-$id'), skipOffstage: false,
      ));
      await tester.pumpAndSettle();
      expect(_subjectKey(StreamDiscoverySection.search, id).hitTestable(), findsOneWidget,
          reason: '$id must stay an independent clickable item');
    }

    for (final id in [40, 41, 42, 43]) {
      await show(id);
    }
    await tester.ensureVisible(find.text('独立作品', skipOffstage: false));
    await tester.pumpAndSettle();
    expect(find.text('独立作品'), findsOneWidget);

    await show(41);
    await _tapVisible(tester, _subjectKey(StreamDiscoverySection.search, 41));
    await tester.pump();
    expect(opened.map((s) => s.id), [41]);
    await show(42);
    await _tapVisible(tester, _subjectKey(StreamDiscoverySection.search, 42));
    await tester.pump();
    expect(opened.map((s) => s.id), [41, 42]);
  });

  testWidgets('search cancels stale requests and preserves query, results and scroll across tabs',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 500));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final slowSearch = Completer<StreamDiscoveryPageResult>();
    final searchRequests = <StreamDiscoveryPageRequest>[];
    final betaItems = <BangumiSubjectCandidate>[
      for (var i = 1; i <= 12; i++) _subject(100 + i, nameCn: 'Beta 作品 $i'),
    ];
    var back = 0;
    final view = StreamDiscoveryView(
      initialSection: StreamDiscoverySection.search,
      onOpenSubject: (_) {},
      onManageSources: () {},
      onBack: () => back++,
      loadSearch: (request) {
        searchRequests.add(request);
        if (request.query == 'alpha search') return slowSearch.future;
        return Future<StreamDiscoveryPageResult>.value(_result(betaItems));
      },
      loadPopular: (_) async => _result([_subject(500, nameCn: '热门条目')]),
    );
    await tester.pumpWidget(_host(view));
    await tester.pump();
    expect(searchRequests, isEmpty);

    await tester.enterText(find.byKey(_searchField), 'alpha search');
    await tester.tap(find.byKey(_searchSubmit));
    await tester.pump();
    expect(searchRequests, hasLength(1));
    var alphaAborted = false;
    unawaited(searchRequests.first.abortTrigger.then<void>((_) {
      alphaAborted = true;
    }));

    await tester.enterText(find.byKey(_searchField), 'beta search');
    await tester.tap(find.byKey(_searchSubmit));
    await tester.pumpAndSettle();
    expect(alphaAborted, isTrue);
    expect(find.text('Beta 作品 1'), findsOneWidget);

    slowSearch.complete(_result([_subject(999, nameCn: '迟到结果')]));
    await tester.pump();
    await tester.pump();
    expect(find.text('迟到结果'), findsNothing);

    final scrollFinder = find.byKey(const ValueKey('stream-discovery-scroll-search'));
    await tester.drag(scrollFinder, const Offset(0, -260));
    await tester.pumpAndSettle();
    final scrollable = find
        .descendant(of: scrollFinder, matching: find.byType(Scrollable))
        .first;
    final offset = tester.state<ScrollableState>(scrollable).position.pixels;
    expect(offset, greaterThan(0));

    await tester.tap(_tab(StreamDiscoverySection.popular));
    await tester.pumpAndSettle();
    expect(find.text('热门条目'), findsOneWidget);

    await tester.tap(_tab(StreamDiscoverySection.search));
    await tester.pumpAndSettle();
    final restored = tester.state<ScrollableState>(scrollable).position.pixels;
    expect(restored, closeTo(offset, 0.5));
    tester.state<ScrollableState>(scrollable).position.jumpTo(0);
    await tester.pumpAndSettle();
    final field = tester.widget<TextField>(find.byKey(_searchField));
    expect(field.controller!.text, 'beta search');
    expect(find.text('Beta 作品 1'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('stream-discovery-back')));
    await tester.pump();
    expect(back, 1);
  });

  testWidgets('popular and favorites load on demand and favorite toggling works without sources',
      (tester) async {
    final requests = <StreamDiscoveryPageRequest>[];
    final opened = <BangumiSubjectCandidate>[];
    final toggled = <BangumiSubjectCandidate>[];
    final view = StreamDiscoveryView(
      onOpenSubject: opened.add,
      onManageSources: () {},
      onBack: () {},
      onToggleFavorite: toggled.add,
      hasConfiguredSources: false,
      loadCurrentSeason: (request) async {
        requests.add(request);
        return _result([_subject(1, nameCn: '当季作品')]);
      },
      loadPopular: (request) async {
        requests.add(request);
        return _result([_subject(2, nameCn: '热门条目')]);
      },
      loadFavorites: (request) async {
        requests.add(request);
        return _result([_subject(3, nameCn: '收藏作品')]);
      },
    );
    await tester.pumpWidget(_host(view));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('stream-discovery-no-sources-banner')), findsOneWidget);

    await tester.tap(_tab(StreamDiscoverySection.popular));
    await tester.pumpAndSettle();
    expect(requests.map((r) => r.section),
        [StreamDiscoverySection.currentSeason, StreamDiscoverySection.popular]);
    expect(find.text('热门条目'), findsOneWidget);
    await _tapVisible(tester, _subjectKey(StreamDiscoverySection.popular, 2));
    await tester.pump();
    expect(opened.map((s) => s.id), [2]);
    await _tapVisible(tester, _favoriteKey(StreamDiscoverySection.popular, 2));
    await tester.pump();
    expect(toggled.map((s) => s.id), [2]);

    await tester.tap(_tab(StreamDiscoverySection.favorites));
    await tester.pumpAndSettle();
    expect(requests.map((r) => r.section), [
      StreamDiscoverySection.currentSeason,
      StreamDiscoverySection.popular,
      StreamDiscoverySection.favorites,
    ]);
    expect(find.text('收藏作品'), findsOneWidget);
    await _tapVisible(tester, _favoriteKey(StreamDiscoverySection.favorites, 3));
    await tester.pump();
    expect(toggled.map((s) => s.id), [2, 3]);
    expect(opened.map((s) => s.id), [2]);
  });

  testWidgets('narrow window navigates all pages without overflow', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    const longTitle = '非常非常长的中文作品标题用于验证窄窗口不会溢出并且可以省略显示';
    const longOriginal = 'A Very Long Original Work Title Used To Verify Narrow Layout Safety';
    final view = StreamDiscoveryView(
      onOpenSubject: (_) {},
      onManageSources: () {},
      onBack: () {},
      onToggleFavorite: (_) {},
      loadCurrentSeason: (_) async =>
          _result([_subject(1, nameCn: longTitle, name: longOriginal)]),
      loadCalendar: (_) async => _result(
        const <BangumiSubjectCandidate>[],
        days: [
          StreamDiscoveryCalendarDay(
            label: '星期一',
            subtitle: '2026年10月5日',
            items: [_subject(2, nameCn: longTitle, name: longOriginal)],
          ),
        ],
      ),
      loadPopular: (_) async => _result([_subject(3, nameCn: longTitle, name: longOriginal)]),
      loadFavorites: (_) async => _result([_subject(4, nameCn: longTitle, name: longOriginal)]),
      loadSearch: (_) async => _result([_subject(5, nameCn: longTitle, name: longOriginal)]),
    );
    await tester.pumpWidget(_host(view));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    for (final section in [
      StreamDiscoverySection.calendar,
      StreamDiscoverySection.popular,
      StreamDiscoverySection.favorites,
      StreamDiscoverySection.search,
    ]) {
      await tester.ensureVisible(_tab(section));
      await tester.pumpAndSettle();
      await tester.tap(_tab(section));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: section.name);
    }
    await tester.enterText(find.byKey(_searchField), longTitle);
    await tester.tap(find.byKey(_searchSubmit));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('accessible labels cover navigation, subjects and favorite actions',
      (tester) async {
    final semantics = tester.ensureSemantics();
    try {
      final view = StreamDiscoveryView(
        hasConfiguredSources: true,
        onOpenSubject: (_) {},
        onManageSources: () {},
        onBack: () {},
        onToggleFavorite: (_) {},
        loadCurrentSeason: (_) async => _result([_subject(1, nameCn: '作品一')]),
      );
      await tester.pumpWidget(_host(view));
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('返回'), findsOneWidget);
      expect(find.bySemanticsLabel('添加播放来源'), findsOneWidget);
      expect(find.bySemanticsLabel('季度新番'), findsOneWidget);
      expect(find.bySemanticsLabel('查看作品：作品一'), findsOneWidget);
      expect(find.bySemanticsLabel('追番 作品一'), findsOneWidget);
    } finally {
      semantics.dispose();
    }
  });

  group('S3-I-03 sparse calendar today selection', () {
    const labels = ['星期一', '星期二', '星期三', '星期四', '星期五', '星期六', '星期日'];

    StreamDiscoveryCalendarDay day(int weekdayId, int id, String nameCn) =>
        StreamDiscoveryCalendarDay(
          label: labels[weekdayId - 1],
          weekdayId: weekdayId,
          items: [_subject(id, nameCn: nameCn)],
        );

    test('resolveCalendarDaySelection handles missing, reordered, Sunday, cross-year and manual selection', () {
      // Missing today (Wed=3) -> no today badge, falls back to first day.
      final missingToday = [day(1, 1, '周一'), day(2, 2, '周二'), day(4, 4, '周四')];
      expect(
        resolveCalendarDaySelection(
          missingToday,
          now: DateTime(2026, 12, 23), // Wed
          hasAnchor: false,
          selected: null,
        ),
        (todayIdx: -1, activeIdx: 0),
      );

      // Missing first half of week (Thu..Sun), today is Fri (5).
      final secondHalf = [day(4, 4, '周四'), day(5, 5, '周五'), day(6, 6, '周六'), day(7, 7, '周日')];
      expect(
        resolveCalendarDaySelection(
          secondHalf,
          now: DateTime(2026, 12, 25), // Fri
          hasAnchor: false,
          selected: null,
        ),
        (todayIdx: 1, activeIdx: 1),
      );

      // Reordered [Sun, Wed, Mon] -> selects exact matching weekdayId.
      final reordered = [day(7, 7, '周日'), day(3, 3, '周三'), day(1, 1, '周一')];
      expect(
        resolveCalendarDaySelection(
          reordered,
          now: DateTime(2026, 12, 21), // Mon
          hasAnchor: false,
          selected: null,
        ),
        (todayIdx: 2, activeIdx: 2),
      );
      expect(
        resolveCalendarDaySelection(
          reordered,
          now: DateTime(2026, 12, 27), // Sun (weekday 7)
          hasAnchor: false,
          selected: null,
        ),
        (todayIdx: 0, activeIdx: 0),
      );

      // Year-end Dec 31 boundary: 2026-12-31 is Thu (4); 2028-12-31 is Sun (7).
      expect(
        resolveCalendarDaySelection(
          reordered + [day(4, 4, '周四')],
          now: DateTime(2026, 12, 31),
          hasAnchor: false,
          selected: null,
        ),
        (todayIdx: 3, activeIdx: 3),
      );
      expect(
        resolveCalendarDaySelection(
          reordered,
          now: DateTime(2028, 12, 31),
          hasAnchor: false,
          selected: null,
        ),
        (todayIdx: 0, activeIdx: 0),
      );

      // Manual selection token follows weekdayId across reorder/expansion.
      final token = calendarDaySelectionToken(day(3, 3, '周三'), 1);
      expect(
        resolveCalendarDaySelection(
          [day(1, 1, '周一'), day(2, 2, '周二'), day(3, 3, '周三'), day(7, 7, '周日')],
          now: DateTime(2026, 12, 27),
          hasAnchor: false,
          selected: token,
        ),
        (todayIdx: 3, activeIdx: 2),
      );
      // When manually selected weekday disappears, fall back to real today.
      expect(
        resolveCalendarDaySelection(
          [day(1, 1, '周一'), day(7, 7, '周日')],
          now: DateTime(2026, 12, 27),
          hasAnchor: false,
          selected: token,
        ),
        (todayIdx: 1, activeIdx: 1),
      );

      // Anchored week never marks today.
      expect(
        resolveCalendarDaySelection(
          reordered,
          now: DateTime(2026, 12, 27),
          hasAnchor: true,
          selected: null,
        ),
        (todayIdx: -1, activeIdx: 0),
      );

      // Missing/invalid weekdayId never falsely marks today.
      const invalid = [
        StreamDiscoveryCalendarDay(label: '星期一', items: []),
        StreamDiscoveryCalendarDay(label: 'Bad0', weekdayId: 0, items: []),
        StreamDiscoveryCalendarDay(label: 'Bad8', weekdayId: 8, items: []),
      ];
      expect(
        resolveCalendarDaySelection(
          invalid,
          now: DateTime(2026, 12, 21),
          hasAnchor: false,
          selected: null,
        ),
        (todayIdx: -1, activeIdx: 0),
      );
    });

    testWidgets('does not mark any day as today when today is missing from sparse list',
        (tester) async {
      final today = DateTime.now().weekday;
      final others = [for (var d = 1; d <= 7; d++) if (d != today) d].take(2).toList();
      final view = StreamDiscoveryView(
        initialSection: StreamDiscoverySection.calendar,
        onOpenSubject: (_) {},
        onManageSources: () {},
        onBack: () {},
        loadCalendar: (_) async => _result(
          const <BangumiSubjectCandidate>[],
          days: [
            day(others[0], 100 + others[0], '异日一'),
            day(others[1], 100 + others[1], '异日二'),
          ],
        ),
      );
      await tester.pumpWidget(_host(view));
      await tester.pumpAndSettle();
      expect(find.text('今天'), findsNothing);
      expect(find.text('异日一'), findsOneWidget);
    });

    testWidgets('marks and selects real today when sparse list shifts indices, and keeps manual weekdayId across refresh',
        (tester) async {
      final today = DateTime.now().weekday;
      final others = [for (var d = 1; d <= 7; d++) if (d != today) d].take(2).toList();
      var call = 0;
      final view = StreamDiscoveryView(
        initialSection: StreamDiscoverySection.calendar,
        onOpenSubject: (_) {},
        onManageSources: () {},
        onBack: () {},
        loadCalendar: (_) async {
          call++;
          if (call == 1) {
            // Place real today NOT at index (today - 1).clamp(0, 2).
            final list = today == 1
                ? [day(others[0], 1, '非今一'), day(others[1], 2, '非今二'), day(today, 3, '今日新番')]
                : [day(today, 3, '今日新番'), day(others[0], 1, '非今一'), day(others[1], 2, '非今二')];
            return _result(const <BangumiSubjectCandidate>[], days: list);
          }
          // After refresh, reorder so others[0] moves from index 1/0 to index 2.
          return _result(
            const <BangumiSubjectCandidate>[],
            days: [
              day(today, 3, '今日新番'),
              day(others[1], 2, '非今二'),
              day(others[0], 1, '非今一'),
            ],
          );
        },
      );
      await tester.pumpWidget(_host(view));
      await tester.pumpAndSettle();
      expect(find.text('今天'), findsOneWidget);
      expect(find.text('今日新番'), findsOneWidget);

      // Manually select others[0], then refresh into reordered list.
      await tester.tap(find.text(labels[others[0] - 1]));
      await tester.pumpAndSettle();
      expect(find.text('非今一'), findsOneWidget);

      await tester.tap(_refreshKey(StreamDiscoverySection.calendar));
      await tester.pumpAndSettle();
      expect(find.text('今天'), findsOneWidget);
      expect(find.text('非今一'), findsOneWidget);
      expect(find.text('非今二'), findsNothing);
    });
  });

  testWidgets('configured sources show manage button and hide banner', (tester) async {
    await tester.pumpWidget(_host(StreamDiscoveryView(
      hasConfiguredSources: true,
      onOpenSubject: (_) {},
      onManageSources: () {},
      loadCurrentSeason: (_) async => _result([_subject(1, nameCn: '作品')]),
    )));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('stream-discovery-no-sources-banner')), findsNothing);
    expect(find.byKey(const ValueKey('stream-discovery-manage-sources')), findsOneWidget);
  });

  testWidgets('discovery cards share circular heart favorite without tooltip and honor reduceMotion', (tester) async {
    final semantics = tester.ensureSemantics();
    try {
      for (final section in [StreamDiscoverySection.currentSeason, StreamDiscoverySection.calendar]) {
        await tester.pumpWidget(_host(StreamDiscoveryView(
          key: ValueKey(section),
          initialSection: section,
          hasConfiguredSources: true,
          favoriteIds: const {2},
          onOpenSubject: (_) {},
          onManageSources: () {},
          onToggleFavorite: (_) {},
          loadCurrentSeason: (_) async => _result([
            _subject(1, nameCn: '未追番'),
            _subject(2, nameCn: '已追番'),
          ]),
          loadCalendar: (_) async => _result(
            const [],
            days: [
              StreamDiscoveryCalendarDay(
                weekdayId: DateTime.now().weekday,
                label: '今天',
                items: [_subject(1, nameCn: '未追番'), _subject(2, nameCn: '已追番')],
              ),
            ],
          ),
        )));
        await tester.pumpAndSettle();
        final unfaved = find.byKey(ValueKey('stream-discovery-favorite-${section.name}-1'));
        final faved = find.byKey(ValueKey('stream-discovery-favorite-${section.name}-2'));
        expect(unfaved, findsOneWidget);
        expect(faved, findsOneWidget);
        expect(find.descendant(of: unfaved, matching: find.byIcon(Icons.favorite_border_rounded)), findsOneWidget);
        expect(find.descendant(of: faved, matching: find.byIcon(Icons.favorite_rounded)), findsOneWidget);
        final content = find.byKey(ValueKey('stream-discovery-scroll-${section.name}'));
        expect(find.descendant(of: content, matching: find.byIcon(Icons.bookmark_rounded)), findsNothing);
        expect(find.descendant(of: content, matching: find.byIcon(Icons.bookmark_border_rounded)), findsNothing);
        expect(find.ancestor(of: unfaved, matching: find.byType(Tooltip)), findsNothing);
        expect(find.ancestor(of: faved, matching: find.byType(Tooltip)), findsNothing);
        expect(find.bySemanticsLabel('追番 未追番'), findsOneWidget);
        expect(find.bySemanticsLabel('取消追番 已追番'), findsOneWidget);
        final favedBox = tester.widget<Container>(
          find.descendant(of: faved, matching: find.byType(Container)).first,
        );
        final favedDec = favedBox.decoration as BoxDecoration;
        expect(favedDec.shape, BoxShape.circle);
        expect(favedDec.color, isNot(_tokens.accentColor));
        expect(favedDec.color!.toARGB32() & 0x00FFFFFF, _tokens.curtainColor.toARGB32() & 0x00FFFFFF);
        final favedIcon = tester.widget<Icon>(
          find.descendant(of: faved, matching: find.byIcon(Icons.favorite_rounded)),
        );
        expect(favedIcon.color, _tokens.accentColor);
      }

      // Non-reduced motion should bounce slightly on toggle.
      await tester.pumpWidget(MaterialApp(
        home: VelaAppearanceScope(
          tokens: VelaVisualTokens.fromPreferences(const AppearancePreferences(reduceMotion: false)),
          child: Scaffold(
            body: StreamDiscoveryView(
              hasConfiguredSources: true,
              onOpenSubject: (_) {},
              onManageSources: () {},
              onToggleFavorite: (_) {},
              loadCurrentSeason: (_) async => _result([_subject(1, nameCn: '动画')]),
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      final btn = _favoriteKey(StreamDiscoverySection.currentSeason, 1);
      await tester.tap(btn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      final animatedScale = tester.widget<ScaleTransition>(
        find.descendant(of: btn, matching: find.byType(ScaleTransition)).first,
      );
      expect(animatedScale.scale.value, greaterThan(1.0));
      await tester.pumpAndSettle();
      expect(animatedScale.scale.value, closeTo(1.0, 0.001));
    } finally {
      semantics.dispose();
    }
  });
}
