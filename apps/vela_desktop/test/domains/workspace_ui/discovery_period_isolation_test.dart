import 'dart:async';
import 'dart:convert';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/index.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/vela_micro_widgets.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery/requests.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_view.dart';

const _calendar = StreamDiscoverySection.calendar;
const _search = StreamDiscoverySection.search;
const _show = BangumiSubjectCandidate(id: 41, name: 'Show', nameCn: '');
const _other = BangumiSubjectCandidate(id: 42, name: 'Other', nameCn: '');
const _ok = StreamDiscoveryPageStatus.complete;

Future<DiscoveryRequestState> _mount(WidgetTester tester, StreamDiscoveryView view) async {
  await tester.binding.setSurfaceSize(const Size(1440, 900));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(MaterialApp(
    home: VelaAppearanceScope(
      tokens: VelaVisualTokens.fromPreferences(const AppearancePreferences(reduceMotion: true)),
      child: Scaffold(body: view),
    ),
  ));
  await tester.pumpAndSettle();
  return tester.state<DiscoveryRequestState>(find.byType(StreamDiscoveryView));
}

// A week retains its Monday, not its request's weekday. Drive the same
// section clock the production view reads, independently of the machine date.
Future<void> _requestAt(WidgetTester t, DateTime date) async {
  await Future<void>.value();
  final view = t.state<DiscoveryRequestState>(find.byType(StreamDiscoveryView));
  view.sections[_calendar]!.requestedAt = date;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    final saved = VelaNetworkSettingsStore.instance;
    VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(persistToDisk: false);
    addTearDown(() => VelaNetworkSettingsStore.instance = saved);
  });

  testWidgets('quarter menu and reversible arrows keep the current boundary fixed', (t) async {
    final requests = <StreamDiscoveryPageRequest>[];
    final latePage = Completer<StreamDiscoveryPageResult>();
    final state = await _mount(t, StreamDiscoveryView(
      onOpenSubject: (_) {}, onManageSources: () {}, hasConfiguredSources: true,
      loadCurrentSeason: (request) async {
        requests.add(request);
        if (requests.length == 3) return latePage.future;
        return const StreamDiscoveryPageResult(items: [_show], status: _ok);
      },
    ));
    final today = requests.single.requestedAt!;
    const names = ['冬季', '春季', '夏季', '秋季'];
    final current = '${today.year} 年 · ${names[(today.month - 1) ~/ 3]}';
    expect(find.text(current), findsOneWidget);
    final left = find.byKey(const ValueKey('period-previous'));
    final right = find.byKey(const ValueKey('period-next'));
    final title = find.byKey(const ValueKey('period-title'));
    final bounds = [for (final target in [left, title, right]) t.getRect(target)];
    expect(bounds.first.width, bounds.last.width);
    expect(t.widget<IconButton>(right).onPressed, isNull);
    await t.tap(right);
    await t.pump();
    expect(requests, hasLength(1));
    await t.tap(title);
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextFormField), '2020');
    await t.pump();
    await t.tap(find.text('冬季').last);
    await t.pumpAndSettle();
    expect(requests.last.anchor, DateTime(2020));
    expect(find.text('2020 年 · 冬季'), findsOneWidget);
    await t.tap(left);
    await t.pump();
    expect(requests.last.anchor, DateTime(2019, 10));
    var aborted = false;
    unawaited(requests.last.abortTrigger.then((_) => aborted = true));
    await t.tap(right);
    await t.pump();
    latePage.complete(const StreamDiscoveryPageResult(items: [_other], status: _ok));
    await t.pumpAndSettle();
    expect(aborted, isTrue);
    expect(requests.last.anchor, DateTime(2020));
    expect(state.sections[StreamDiscoverySection.currentSeason]!.items.single.id, _show.id);
    expect([for (final target in [left, title, right]) t.getRect(target)], bounds);
    await t.tap(find.text('本季'));
    await t.pumpAndSettle();
    expect(requests.last.anchor, isNull);
    expect(t.widget<IconButton>(right).onPressed, isNull);
    expect(find.text(current), findsOneWidget);
  });

  testWidgets('seven day strip keeps sparse evidence, cross-year dates and visibility', (t) async {
    final monday = DateTime(2026, 12, 28);
    var calls = 0;
    final state = await _mount(t, StreamDiscoveryView(
      initialSection: _calendar,
      onOpenSubject: (_) {}, onManageSources: () {}, hasConfiguredSources: true,
      loadCalendar: (request) async {
        calls++;
        await _requestAt(t, monday);
        return StreamDiscoveryPageResult(
          status: _ok, items: const [],
          week: DiscoveryWeek(date: monday, requestedAt: monday, source: DiscoveryWeekSource.calendar),
          calendarDays: const [
            StreamDiscoveryCalendarDay(weekdayId: 1, label: '周一', items: []),
            StreamDiscoveryCalendarDay(weekdayId: 7, label: '周日', items: [_show]),
          ],
        );
      },
    ));
    expect(find.text('2026 年 12 月 28 日 – 2027 年 1 月 3 日'), findsOneWidget);
    final next = find.byKey(const ValueKey('period-next'));
    expect(t.widget<IconButton>(next).onPressed, isNull);
    final days = [for (var i = 1; i <= 7; i++) find.byKey(ValueKey('weekday-$i'))];
    final cells = [for (final day in days) t.getRect(day)];
    expect(cells.map((cell) => cell.width), everyElement(closeTo(cells.first.width, .01)));
    expect(cells.map((cell) => cell.top), everyElement(cells.first.top));
    expect(find.text('未知'), findsNWidgets(5));
    expect(find.text('12/28'), findsOneWidget);
    expect(find.text('1/3'), findsOneWidget);
    expect(find.descendant(of: days.first, matching: find.text('今天')), findsOneWidget);
    expect(find.descendant(of: days.first, matching: find.byIcon(Icons.circle)), findsOneWidget);
    await t.tap(days.first);
    await t.pumpAndSettle();
    expect(find.text('当天暂无更新'), findsOneWidget);
    await t.tap(days.last);
    await t.pumpAndSettle();
    expect(state.selectedCalendarDayIndex, -7);
    await t.binding.setSurfaceSize(const Size(420, 820));
    await t.pumpAndSettle();
    expect(t.getRect(days.last).right, lessThanOrEqualTo(420));
    expect(t.getRect(days.last).left, greaterThan(0));
    expect(t.takeException(), isNull);
    expect(calls, 1);
  });

  testWidgets('Sunday to Monday resets the dated header and today dot, not manual selection',
      (t) async {
    var now = DateTime(2027, 1, 3);
    final state = await _mount(t, StreamDiscoveryView(
      initialSection: _calendar, onOpenSubject: (_) {}, onManageSources: () {},
      hasConfiguredSources: true,
      loadCalendar: (_) async {
        await _requestAt(t, now);
        return StreamDiscoveryPageResult(
          items: const [], status: _ok,
          week: DiscoveryWeek(date: now, requestedAt: now, source: DiscoveryWeekSource.calendar),
          calendarDays: const [
            StreamDiscoveryCalendarDay(weekdayId: 7, label: '周日', items: [_other]),
            StreamDiscoveryCalendarDay(weekdayId: 1, label: '周一', items: [_show]),
          ],
        );
      },
    ));
    Finder day(int i) => find.byKey(ValueKey('weekday-$i'));
    expect(find.descendant(of: day(7), matching: find.text('今天')), findsOneWidget);
    await t.tap(day(7));
    await t.pumpAndSettle();
    expect(state.selectedCalendarDayIndex, -7);
    now = DateTime(2027, 1, 4);
    await t.tap(find.byKey(const ValueKey('stream-discovery-refresh-calendar')));
    await t.pumpAndSettle();
    expect(find.text('2027 年 1 月 4 日 – 2027 年 1 月 10 日'), findsOneWidget);
    expect(find.descendant(of: day(1), matching: find.text('今天')), findsOneWidget);
    expect(find.descendant(of: day(7), matching: find.text('今天')), findsNothing);
    expect(state.selectedCalendarDayIndex, -7);
    expect(find.text('1/10 · 周日 · 1 部更新'), findsOneWidget);
  });

  test('sparse cross-year week is dated evidence and missing week is unavailable', () async {
    final paths = <String>[];
    final store = BangumiDiscoveryStore(client: HttpBangumiSearchClient(client: MockClient((request) async {
      paths.add(request.url.path);
      return http.Response(jsonEncode({
        'total': 4,
        'data': [
          for (var i = 0; i < 4; i++)
            {
              'id': 100 + i, 'subjectID': 41, 'type': 0, 'sort': i + 1, 'name': 'Ep',
              if (i < 3) 'airdate': ['2026-12-28', '2027-01-03', '2027-01-04'][i],
            },
        ],
      }), 200);
    })));
    addTearDown(store.client.close);
    expect((await store.refreshEpisodeCatalog(41)).isComplete, isTrue);
    final loader = store.calendarLoader(now: DateTime(2027, 1, 18));
    Future<StreamDiscoveryPageResult> week(DateTime anchor) => loader(StreamDiscoveryPageRequest(
      section: _calendar, page: 0, pageSize: 20, query: '', refresh: false,
      abortTrigger: Completer<void>().future, anchor: anchor, knownSubjects: const [_show],
    ));
    final days = await week(DateTime(2027, 1, 3));
    expect(days.calendarDays.map((d) => d.weekdayId), [1, 7]);
    expect((await week(DateTime(2027, 1, 4))).calendarDays.single.weekdayId, 1);
    final empty = await week(DateTime(2027, 1, 11));
    expect(paths, ['/p1/subjects/41/episodes']);
    expect(empty.calendarDays, isEmpty);
    expect(empty.status, StreamDiscoveryPageStatus.failed);
    expect(empty.message, contains('不可用'));
    expect(empty.week!.unavailableReason, empty.message);
    expect(empty.week!.source, DiscoveryWeekSource.unavailable);
    expect(empty.week!.canPrevious, isTrue);
    expect(days.week!.source, DiscoveryWeekSource.datedEpisodes);
    expect(days.week!.start, DateTime(2026, 12, 28));
    expect(days.week!.endExclusive, DateTime(2027, 1, 4));
    expect(days.week!.dateOf(7), DateTime(2027, 1, 3));
    expect(days.week!.dateOf(0), isNull);
    expect(days.week!.canPrevious, isFalse);
    expect(days.week!.canNext, isTrue);
  });

  testWidgets('two weeks through a gap keep subjects and manual Sunday on return', (tester) async {
    final requests = <StreamDiscoveryPageRequest>[];
    final state = await _mount(tester, StreamDiscoveryView(
      initialSection: _calendar,
      onOpenSubject: (_) {},
      onManageSources: () {},
      loadCalendar: (request) async {
        requests.add(request);
        if (requests.length == 2) {
          return const StreamDiscoveryPageResult(items: [], status: StreamDiscoveryPageStatus.failed);
        }
        return const StreamDiscoveryPageResult(items: [], status: _ok, calendarDays: [
          StreamDiscoveryCalendarDay(weekdayId: 1, label: 'Mon', items: [_other]),
          StreamDiscoveryCalendarDay(weekdayId: 7, label: 'Sun', items: [_show]),
        ]);
      },
    ));
    await tester.tap(find.byKey(const ValueKey('stream-calendar-day-1')));
    await tester.pumpAndSettle();
    expect(state.selectedCalendarDayIndex, -7);
    for (final label in ['上一周', '上一周', '下一周', '本周']) {
      final key = label == '上一周' ? 'period-previous' : 'period-next';
      await tester.tap(label == '本周' ? find.text(label) : find.byKey(ValueKey(key)));
      await tester.pumpAndSettle();
    }
    final first = requests[1].anchor!;
    expect(first.weekday, DateTime.monday);
    expect(requests[2].anchor, DateTime(first.year, first.month, first.day - 7));
    expect(requests[3].anchor, first);
    expect(requests[4].anchor, isNull);
    expect((requests[2].knownSubjects.contains(_show), state.selectedCalendarDayIndex), (true, -7));
  });

  testWidgets('changing filters aborts raw page two and ignores its late rows', (tester) async {
    final pending = Completer<StreamDiscoveryPageResult>();
    final requests = <StreamDiscoveryPageRequest>[];
    var aborted = false;
    final state = await _mount(tester, StreamDiscoveryView(
      initialSection: _search,
      onOpenSubject: (_) {},
      onManageSources: () {},
      loadSearch: (request) async {
        requests.add(request);
        if (request.page == 1) {
          request.abortTrigger.then((_) => aborted = true);
          return pending.future;
        }
        return StreamDiscoveryPageResult(
          items: request.filters == null ? [_show] : [_other],
          status: _ok, hasMore: request.filters == null,
        );
      },
    ));
    state.submitSearch();
    await tester.pumpAndSettle();
    state.loadMore(_search);
    final applying = state.chooseFilters();
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField).first, 'A、B；C');
    await tester.tap(find.text('应用'));
    await tester.pumpAndSettle();
    await applying;
    pending.complete(const StreamDiscoveryPageResult(items: [_show], status: _ok));
    await tester.pumpAndSettle();
    expect(aborted, isTrue);
    expect(requests.map((r) => r.offset), [0, 20, 0]);
    expect(requests.last.filters!.tagGroups, [['A', 'B'], ['C']]);
    final item = state.sections[_search]!.items.single;
    expect((item.id, item.name, item.nameCn), (_other.id, _other.name, _other.nameCn));
    expect(state.sections[StreamDiscoverySection.popular]!.filters, isNull);
  });

  testWidgets('rank choices inherit theme, badges use positive upstream ranks only', (tester) async {
    const popular = StreamDiscoverySection.popular;
    await _mount(tester, StreamDiscoveryView(
      initialSection: popular,
      onOpenSubject: (_) {},
      onManageSources: () {},
      loadPopular: (_) async => const StreamDiscoveryPageResult(status: _ok, items: [
        _show,
        BangumiSubjectCandidate(id: 42, name: 'Zero', nameCn: '', rank: 0),
        BangumiSubjectCandidate(id: 43, name: 'Ranked', nameCn: '', rank: 123456789),
      ]),
    ));
    expect(find.textContaining('#'), findsOneWidget);
    expect(find.text('#123456789'), findsOneWidget);
    final track = find.byKey(const ValueKey('discovery-rank-track'));
    final choices = tester.widgetList<VelaFocusableButton>(
      find.descendant(of: track, matching: find.byType(VelaFocusableButton)),
    );
    expect(choices.map((choice) => choice.label), ['热度', '页内排名', '页内评分']);
    expect(choices.map((choice) => choice.selected), [true, false, false]);
    expect(find.descendant(of: track, matching: find.byType(Icon)), findsNothing);
    for (final choice in choices) {
      final node = tester.getSemantics(find.bySemanticsLabel(choice.label!));
      expect(node, isSemantics(isButton: true, isSelected: choice.selected!, hasTapAction: true));
    }
  });
  testWidgets('quarter jump resets raw offset and retires the late previous page', (tester) async {
    const season = StreamDiscoverySection.currentSeason;
    final pending = Completer<StreamDiscoveryPageResult>();
    final seen = <StreamDiscoveryPageRequest>[];
    final state = await _mount(tester, StreamDiscoveryView(
      onOpenSubject: (_) {},
      onManageSources: () {},
      loadCurrentSeason: (request) async {
        seen.add(request);
        if (request.page > 0) return pending.future;
        return StreamDiscoveryPageResult(
          items: request.anchor == null ? [_show] : [_other], status: _ok, hasMore: true,
        );
      },
    ));
    state.loadMore(season);
    await tester.tap(find.byKey(const ValueKey('period-previous')));
    await tester.pumpAndSettle();
    pending.complete(const StreamDiscoveryPageResult(items: [_show], status: _ok));
    await tester.pumpAndSettle();
    expect(state.sections[season]!.items, [_other]);
    expect(seen.map((r) => r.offset), [0, 20, 0]);
    final today = DateTime.now();
    expect(seen.last.anchor, DateTime(today.year, ((today.month - 1) ~/ 3) * 3 - 2));
    await tester.tap(find.text('本季'));
    await tester.pumpAndSettle();
    expect(seen.last.anchor, isNull);
  });

  testWidgets('production loader crosses a gap to dated evidence and stops at the oldest week', (tester) async {
    final now = DateTime.now();
    final monday = DiscoveryWeek.monday(now);
    final oldest = DateTime(monday.year, monday.month, monday.day - 14);
    final date = oldest.toIso8601String().split('T').first;
    final paths = <String>[];
    final store = BangumiDiscoveryStore(client: HttpBangumiSearchClient(client: MockClient((request) async {
      paths.add(request.url.path);
      return http.Response(jsonEncode(request.url.path == '/calendar' ? [
        {
          'weekday': {'id': 1, 'en': 'Mon'},
          'items': [{'id': 41, 'type': 2, 'name': 'Show'}],
        },
      ] : {
        'total': 1,
        'data': [
          {'id': 101, 'subjectID': 41, 'type': 0, 'sort': 1, 'name': 'Ep', 'airdate': date},
        ],
      }), 200);
    })));
    addTearDown(store.client.close);
    expect((await store.refreshEpisodeCatalog(41)).isComplete, isTrue);
    final state = await _mount(tester, StreamDiscoveryView(
      initialSection: _calendar,
      onOpenSubject: (_) {},
      onManageSources: () {},
      loadCalendar: store.calendarLoader(),
    ));
    final page = state.sections[_calendar]!;
    expect(page.week!.source, DiscoveryWeekSource.calendar);
    expect(page.week!.canNext, isFalse);
    final previous = find.byKey(const ValueKey('period-previous'));
    await tester.tap(previous);
    await tester.pumpAndSettle();
    expect(page.week!.unavailableReason, contains('不可用'));
    expect(page.calendarDays, isEmpty);
    await tester.tap(previous);
    await tester.pumpAndSettle();
    expect(page.calendarDays.single.items.single.id, 41);
    expect(page.week!.start, oldest);
    expect(tester.widget<IconButton>(previous).onPressed, isNull);
    expect(paths, ['/p1/subjects/41/episodes', '/calendar']);
    await tester.tap(find.text('本周'));
    await tester.pumpAndSettle();
    expect(page.week!.start, monday);
    expect(page.week!.source, DiscoveryWeekSource.calendar);
    expect(page.weekSubjects, isEmpty);
  });
}
