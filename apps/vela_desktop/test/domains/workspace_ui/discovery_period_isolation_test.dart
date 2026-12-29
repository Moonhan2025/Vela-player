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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    final saved = VelaNetworkSettingsStore.instance;
    VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(persistToDisk: false);
    addTearDown(() => VelaNetworkSettingsStore.instance = saved);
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
      await tester.tap(find.text(label));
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

  testWidgets('rank chips inherit theme, badges use positive upstream ranks only', (tester) async {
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
    final chips = tester.widgetList<ChoiceChip>(find.byType(ChoiceChip));
    expect(chips.map((chip) => chip.showCheckmark), [false, false, false]);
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
    await tester.tap(find.text('上一季'));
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
    final previous = find.widgetWithText(TextButton, '上一周');
    await tester.tap(previous);
    await tester.pumpAndSettle();
    expect(page.week!.unavailableReason, contains('不可用'));
    expect(page.calendarDays, isEmpty);
    await tester.tap(previous);
    await tester.pumpAndSettle();
    expect(page.calendarDays.single.items.single.id, 41);
    expect(page.week!.start, oldest);
    expect(tester.widget<TextButton>(previous).onPressed, isNull);
    expect(paths, ['/p1/subjects/41/episodes', '/calendar']);
    await tester.tap(find.text('本周'));
    await tester.pumpAndSettle();
    expect(page.week!.start, monday);
    expect(page.week!.source, DiscoveryWeekSource.calendar);
    expect(page.weekSubjects, isEmpty);
  });
}
