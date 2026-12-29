import 'dart:async';
import 'dart:ui' show PointerDeviceKind;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/index.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart' show BangumiSearchMetadata;
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_view.dart';

const _complete = StreamDiscoveryPageStatus.complete;
const _rank = 9223372036854775807;
const _long = '标题很长的剧集，保留原来的两行标题和海报比例，不因排名改变网格，也不挤占收藏按钮';
const _items = [
  BangumiSubjectCandidate(id: 1, name: _long, nameCn: '', rank: _rank),
  BangumiSubjectCandidate(id: 2, name: 'Unknown', nameCn: ''),
  BangumiSubjectCandidate(id: 3, name: 'Zero', nameCn: '', rank: 0),
  BangumiSubjectCandidate(id: 4, name: 'Negative', nameCn: '', rank: -4),
  BangumiSubjectCandidate(id: 5, name: 'Known', nameCn: '', rank: 31),
  BangumiSubjectCandidate(id: 6, name: 'Next row', nameCn: ''),
];

Finder _key(String value) => find.byKey(ValueKey(value));
Finder _poster(int id) => _key('stream-discovery-subject-popular-$id');

Future<void> _mount(
  WidgetTester tester,
  StreamDiscoveryView view, {
  VelaSurfaceTheme surface = VelaSurfaceTheme.chromaticDark,
  bool reduceMotion = true,
}) async {
  await tester.binding.setSurfaceSize(const Size(1440, 900));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final tokens = VelaVisualTokens.fromPreferences(
    AppearancePreferences(surfaceTheme: surface, reduceMotion: reduceMotion),
  );
  await tester.pumpWidget(MaterialApp(
    home: VelaAppearanceScope(
      tokens: tokens,
      child: Scaffold(backgroundColor: tokens.canvasColor, body: view),
    ),
  ));
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, String label) async {
  await tester.tap(find.text(label));
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    final saved = VelaNetworkSettingsStore.instance;
    VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(persistToDisk: false);
    addTearDown(() => VelaNetworkSettingsStore.instance = saved);
  });

  for (final surface in VelaSurfaceTheme.values) {
    testWidgets('footer paging and toolbar geometry on $surface', (tester) async {
      final pages = <int>[];
      final next = Completer<StreamDiscoveryPageResult>();
      await _mount(tester, StreamDiscoveryView(
        initialSection: StreamDiscoverySection.popular,
        hasConfiguredSources: true,
        onOpenSubject: (_) {},
        onManageSources: () {},
        loadPopular: (request) async {
          pages.add(request.page);
          if (request.page == 1) return next.future;
          return StreamDiscoveryPageResult(
            items: [_items.first], status: _complete, hasMore: true,
          );
        },
      ), surface: surface, reduceMotion: false);
      final more = _key('stream-discovery-more-popular');
      final refresh = _key('stream-discovery-refresh-popular');
      final label = find.text('加载更多');
      final rect = tester.getRect(more);
      const toolbarRect = Rect.fromLTRB(1343, 55.5, 1412, 86.5);
      expect(tester.getRect(refresh), toolbarRect);
      expect(tester.getRect(_poster(1)).topLeft, const Offset(28, 162));
      expect(rect.center.dx, 720);
      expect(rect.height, greaterThanOrEqualTo(40));
      final text = tester.getRect(label);
      final icon = tester.getRect(find.descendant(of: more, matching: find.byIcon(Icons.expand_more_rounded)));
      expect(icon.center.dy, closeTo(text.center.dy, .5));
      expect([text.top - rect.top, rect.bottom - text.bottom], everyElement(greaterThanOrEqualTo(9)));
      expect([icon.left - rect.left, rect.right - text.right], everyElement(greaterThanOrEqualTo(18)));
      final tokens = VelaAppearanceScope.of(tester.element(label));
      Material button() => tester.widget(find.descendant(of: more, matching: find.byType(Material)));
      BorderSide edge() => (button().shape! as RoundedRectangleBorder).side;
      expect(button().color, tokens.controlFillColor);
      expect(edge(), BorderSide(color: tokens.hairlineBorderColor));
      final focus = Focus.of(tester.element(label));
      focus.requestFocus();
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(focus.hasFocus, isFalse);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(focus.hasFocus, isTrue);
      expect(edge(), BorderSide(color: tokens.focusRingColor, width: 2));
      expect(tester.getRect(more), rect);
      expect(tester.getRect(refresh), toolbarRect);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer();
      addTearDown(mouse.removePointer);
      await mouse.moveTo(rect.center);
      await tester.pumpAndSettle();
      expect(button().color, tokens.controlHoverFillColor);
      await mouse.down(rect.center);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(button().color, tokens.controlActiveFillColor);
      expect(tester.getRect(more).width, lessThan(rect.width));
      await mouse.up();
      await tester.pump();
      expect(more, findsNothing);
      expect(_key('stream-discovery-cancel-popular'), findsOneWidget);
      next.complete(StreamDiscoveryPageResult(items: [_items[1]], status: _complete));
      await tester.pumpAndSettle();
      expect(pages, [0, 1]);
      expect(more, findsNothing);
      expect(tester.getRect(refresh), toolbarRect);
      expect(find.text('已加载全部'), findsOneWidget);
    });

    testWidgets('source badge stays readable and missing rank stays absent on $surface', (tester) async {
      await _mount(tester, StreamDiscoveryView(
        initialSection: StreamDiscoverySection.popular,
        hasConfiguredSources: true,
        onOpenSubject: (_) {},
        onManageSources: () {},
        onToggleFavorite: (_) {},
        loadPopular: (_) async => StreamDiscoveryPageResult(status: _complete, items: [
          _items[1],
          for (final rank in [7, 42, 1024])
            BangumiSubjectCandidate(id: rank, name: 'Show $rank', nameCn: '', rank: rank),
        ]),
      ), surface: surface);
      expect(_items[1].discoveryRank, isNull);
      expect(_poster(2), findsOneWidget);
      expect(find.textContaining('#'), findsNWidgets(3));
      for (final rank in [7, 42, 1024]) {
        final badge = find.text('#$rank');
        final bounds = tester.getRect(badge);
        final card = tester.getRect(_poster(rank));
        expect(bounds.left, closeTo(card.left + 10, .01));
        expect(bounds.right + 4, lessThan(tester.getRect(_key('stream-discovery-favorite-popular-$rank')).left));
        expect(DefaultTextStyle.of(tester.element(badge)).style.fontSize, VelaTypographyTokens.caption);
        expect(bounds.height, lessThan(VelaTypographyTokens.caption * 2));
      }
    });

    testWidgets('real ranks, five columns and independent targets on $surface', (tester) async {
      final opened = <int>[];
      final favorites = <int>[];
      await _mount(tester, StreamDiscoveryView(
        initialSection: StreamDiscoverySection.popular,
        hasConfiguredSources: true,
        favoriteIds: const {1},
        onOpenSubject: (item) => opened.add(item.id),
        onToggleFavorite: (item) => favorites.add(item.id),
        onManageSources: () {},
        loadPopular: (_) async => const StreamDiscoveryPageResult(items: _items, status: _complete),
      ), surface: surface);

      final badge = find.text('#$_rank');
      final favorite = _key('stream-discovery-favorite-popular-1');
      expect(find.textContaining('#'), findsNWidgets(2));
      expect(find.text('#31'), findsOneWidget);
      final context = tester.element(badge);
      final tokens = VelaAppearanceScope.of(context);
      final colors = tokens.statusColors(tokens.accentColor);
      expect(DefaultTextStyle.of(context).style.color, colors.fg);
      expect(Theme.of(context).canvasColor, colors.bg);
      final first = tester.getRect(_poster(1));
      expect(first.width, closeTo((1440 - 56 - 4 * 12) / 5, .01));
      expect(first.height, closeTo(first.width * 1.5, .01));
      expect(tester.getRect(_poster(5)).top, first.top);
      expect(tester.getRect(_poster(6)).top, greaterThan(first.bottom));
      expect(tester.widget<Text>(find.text(_long)).maxLines, 2);

      for (final width in [1440.0, 420.0]) {
        await tester.binding.setSurfaceSize(Size(width, 900));
        await tester.pumpAndSettle();
        final text = tester.getRect(badge);
        final card = tester.getRect(_poster(1));
        expect(text.left, closeTo(card.left + 10, .01));
        expect(text.right + 4, lessThan(tester.getRect(favorite).left));
        expect(tester.takeException(), isNull);
      }
      await tester.tapAt(tester.getCenter(badge));
      await tester.pumpAndSettle();
      await tester.tap(favorite);
      await tester.pumpAndSettle();
      expect(opened, [1]);
      expect(favorites, [1]);
    });
  }

  testWidgets('page sorts, refresh and season round trip keep source ranks and separate state', (tester) async {
    final requests = <StreamDiscoveryPageRequest>[];
    await _mount(tester, StreamDiscoveryView(
      initialSection: StreamDiscoverySection.popular,
      hasConfiguredSources: true,
      onOpenSubject: (_) {},
      onManageSources: () {},
      loadPopular: (request) async {
        requests.add(request);
        return const StreamDiscoveryPageResult(items: _items, status: _complete);
      },
      loadCurrentSeason: (request) async {
        requests.add(request);
        return const StreamDiscoveryPageResult(items: _items, status: _complete);
      },
    ));
    final bounds = tester.getRect(_poster(1));
    for (final label in ['页内排名', '页内评分', '热度', '页内排名']) {
      await _tap(tester, label);
      final chips = tester.widgetList<ChoiceChip>(find.byType(ChoiceChip));
      expect(chips.map((chip) => chip.showCheckmark), [false, false, false]);
      expect((chips.singleWhere((chip) => chip.selected).label as Text).data, label);
      expect(tester.getRect(_poster(1)), bounds);
      expect(find.text('#31'), findsOneWidget);
    }
    await tester.tap(_key('stream-discovery-refresh-popular'));
    await tester.pumpAndSettle();
    expect(requests.last.refresh, isTrue);
    expect(requests.map((r) => r.filters?.sort), [null, 'rank', 'score', null, 'rank', 'rank']);
    await tester.tap(_key('stream-discovery-tab-currentSeason'));
    await tester.pumpAndSettle();
    expect(find.textContaining('#'), findsNothing);
    expect(find.text('下一季'), findsNothing);
    await _tap(tester, '上一季');
    expect(requests.last.anchor, isNotNull);
    expect(requests.last.filters, isNull);
    await _tap(tester, '本季');
    expect(requests.last.anchor, isNull);
    expect(requests.every((r) => r.page == 0), isTrue);
    await tester.tap(_key('stream-discovery-tab-popular'));
    await tester.pumpAndSettle();
    expect(tester.widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '页内排名')).selected, isTrue);
    expect(tester.getRect(_poster(1)), bounds);
  });

  testWidgets('manual weekday follows sparse dates and survives a gap without invented records', (tester) async {
    final requests = <StreamDiscoveryPageRequest>[];
    const reason = '该周放送表不可用，缺少分集日期';
    final monday = StreamDiscoveryCalendarDay(weekdayId: 1, label: '周一', items: [_items[1]]);
    final sunday = StreamDiscoveryCalendarDay(weekdayId: 7, label: '周日', items: _items.sublist(1, 5));
    await _mount(tester, StreamDiscoveryView(
      initialSection: StreamDiscoverySection.calendar,
      hasConfiguredSources: true,
      onOpenSubject: (_) {},
      onManageSources: () {},
      loadCalendar: (request) async {
        requests.add(request);
        final now = request.requestedAt!;
        final current = DiscoveryWeek.monday(now);
        DateTime before(int days) => DateTime(current.year, current.month, current.day - days);
        final date = request.anchor ?? current;
        final missing = date == before(14);
        return StreamDiscoveryPageResult(
          status: missing ? StreamDiscoveryPageStatus.failed : _complete,
          message: missing ? reason : null,
          items: const [],
          calendarDays: missing ? [] : date == current ? [monday, sunday]
              : date == before(7) ? [monday] : [sunday, monday],
          week: DiscoveryWeek(
            date: date,
            requestedAt: now,
            earliest: before(21),
            source: missing ? DiscoveryWeekSource.unavailable
                : date == current ? DiscoveryWeekSource.calendar : DiscoveryWeekSource.datedEpisodes,
            unavailableReason: missing ? reason : null,
          ),
        );
      },
    ));
    expect(find.text('下一周'), findsNothing);
    final day = _key('stream-calendar-day-1');
    Focus.of(tester.element(find.descendant(of: day, matching: find.text('周日')))).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    Rect card(int id) => tester.getRect(_key('stream-calendar-card-$id'));
    expect(card(2).width, closeTo((1440 - 56 - 2 * 14) / 3, .01));
    expect(card(4).top, card(2).top);
    expect(card(5).top, greaterThan(card(2).bottom));
    await _tap(tester, '评分优先');
    await _tap(tester, '上一周');
    expect(find.text('今天'), findsNothing);
    expect(find.text('周日'), findsNothing);
    final first = requests.last.anchor!;
    expect(find.text('${first.month}/${first.day} · 周一 · 1 部更新'), findsOneWidget);
    await _tap(tester, '上一周');
    expect(find.text(reason), findsOneWidget);
    expect(find.text('周一'), findsNothing);
    await _tap(tester, '上一周');
    final oldest = requests.last.anchor!;
    final date = DateTime(oldest.year, oldest.month, oldest.day + 6);
    expect(find.text('${date.month}/${date.day} · 周日 · 4 部更新'), findsOneWidget);
    expect(find.text('今天'), findsNothing);
    final previous = find.widgetWithText(TextButton, '上一周');
    expect(tester.widget<TextButton>(previous).onPressed, isNull);
    await tester.tap(previous);
    await tester.pumpAndSettle();
    expect(requests, hasLength(4));
    await _tap(tester, '下一周');
    expect(find.text(reason), findsOneWidget);
    await _tap(tester, '本周');
    expect(requests.last.anchor, isNull);
    expect(find.textContaining('周日 · 4 部更新'), findsOneWidget);
    expect(find.text(reason), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
