import 'dart:async';
import 'dart:collection';
import 'dart:ui' show PointerDeviceKind;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/index.dart';
import 'package:vela_desktop/src/ui/command_palette_overlay.dart';
import 'package:vela_desktop/src/ui/shell/shell_command_palette_helper.dart';
import 'package:vela_desktop/src/ui/shell/shell_stream_palette.dart';
import 'package:vela_desktop/src/ui/shell/workspace_shell/workspace_history_and_labels.dart';
import 'package:vela_desktop/src/ui/workspace/history/history_sections.dart';
import 'package:vela_desktop/src/ui/workspace/search/workspace_search_page.dart';

class _SnapshotRows extends ListBase<WorkspaceHistoryRow> {
  _SnapshotRows(this.row);
  final WorkspaceHistoryRow row;
  int reads = 0;
  @override
  int get length => 1;
  @override
  set length(int size) => throw UnsupportedError('snapshot');
  @override
  WorkspaceHistoryRow operator [](int index) {
    RangeError.checkValidIndex(index, this);
    reads++;
    return row;
  }
  @override
  void operator []=(int index, WorkspaceHistoryRow value) =>
      throw UnsupportedError('snapshot');
}

class _Player extends Fake implements VelaPlayerController {
  @override
  bool mediaVisible = false;

  final requests = <Completer<List<BangumiSubjectCandidate>>>[];
  final aborted = <String>[];

  @override
  Future<List<BangumiSubjectCandidate>> searchBangumiAnime(
    String keyword, {Future<void>? abortTrigger}
  ) {
    final request = Completer<List<BangumiSubjectCandidate>>();
    requests.add(request);
    unawaited(abortTrigger!.then((_) => aborted.add(keyword)));
    return request.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #pushToast) return null;
    return super.noSuchMethod(invocation);
  }
}

CommandPaletteEntry _series(String id, String title) => CommandPaletteEntry(
  id: 'series:$id', kind: CommandPaletteEntryKind.recentWatch, title: title,
);

Future<void> _ctrlK(WidgetTester tester) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pump();
}

void _compose(WidgetTester tester) {
  tester.testTextInput.updateEditingValue(const TextEditingValue(
    text: 'dan',
    selection: TextSelection.collapsed(offset: 3),
    composing: TextRange(start: 0, end: 3),
  ));
}

void main() {
  late _Player player;
  late ShellSearchActions actions;
  late GlobalKey<WorkspaceSearchPageState> key;
  late List<CommandPaletteEntry> entries;
  late List<Object> events;
  List<HistorySection>? history;
  WorkspaceSearchLocation? location;
  var version = 0;
  var current = true;
  var closes = 0;

  setUp(() {
    player = _Player();
    key = GlobalKey<WorkspaceSearchPageState>();
    version = 0;
    current = true;
    closes = 0;
    history = null;
    location = null;
    events = [];
    entries = [
      _series('a', '番剧 · 正在追的番剧'),
      _series('b', '弹幕测试'),
      const CommandPaletteEntry(id: 'source:emby', title: '片源 · Emby 家庭库',
          kind: CommandPaletteEntryKind.controlCenterSection),
      ...streamPaletteEntries,
    ];
    actions = ShellSearchActions(
      controller: player,
      openSeries: (id) async { events.add(id); },
      openSource: (id) async { events.add(id); },
      openSettings: (match, serial) => events.add(match.target),
      openSubject: events.add,
      openDiscoveryTab: () => events.add('discover'),
      openOnlineSourcesSegment: () => events.add('rules'),
    );
    addTearDown(actions.dispose);
  });

  Future<void> open(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: WorkspaceSearchPage(
      key: key, entries: entries, actions: actions, history: history,
      version: version, isCurrent: () => current, restore: location,
      onClose: () => closes++,
    ))));
    await tester.pump();
  }

  final field = find.descendant(of: find.byType(CommandPaletteOverlay),
      matching: find.byType(TextField));
  bool editing(WidgetTester tester) =>
      tester.widget<EditableText>(find.byType(EditableText)).focusNode.hasFocus;

  for (final hover in [false, true]) {
    testWidgets('one Escape exits after repeated search shortcuts, return hint visible=$hover', (t) async {
      await open(t);
      final state = key.currentState;
      await _ctrlK(t);
      await _ctrlK(t);
      expect(key.currentState, same(state));
      expect(editing(t), isTrue);
      if (hover) {
        final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer();
        addTearDown(mouse.removePointer);
        await mouse.moveTo(t.getCenter(find.byIcon(Icons.arrow_back_rounded)));
        await t.pump(const Duration(milliseconds: 650));
        await t.pumpAndSettle();
        // Normal layout displays the Esc keycap in the title row, so no duplicate tooltip.
        expect(find.text('返回 · Esc'), findsNothing);
      }
      expect(closes, 0);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pump();
      expect(closes, 1);
      expect(events, isEmpty);
      expect(player.requests, isEmpty);
      await t.pumpWidget(const SizedBox());
      await t.pumpAndSettle();
      expect(find.text('返回 · Esc'), findsNothing);
    });
  }

  testWidgets('header keycaps align with input right edge in normal mode, compact keeps Esc tooltip', (t) async {
    await t.binding.setSurfaceSize(const Size(900, 600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await open(t);
    for (final cap in ['↑', '↓', 'Enter', 'Esc', '选择', '打开', '返回']) {
      expect(find.text(cap), findsOneWidget);
    }
    final inputBox = find.ancestor(of: field, matching: find.byType(DecoratedBox)).first;
    expect(t.getTopRight(find.text('返回')).dx, closeTo(t.getTopRight(inputBox).dx, 1.0));
    await t.binding.setSurfaceSize(const Size(480, 600));
    await t.pump();
    expect(find.text('选择'), findsNothing);
    final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer();
    addTearDown(mouse.removePointer);
    await mouse.moveTo(t.getCenter(find.byIcon(Icons.arrow_back_rounded)));
    await t.pump(const Duration(milliseconds: 650));
    await t.pumpAndSettle();
    expect(find.text('返回 · Esc'), findsOneWidget);
  });

  testWidgets('return hint leaves composition, an upper menu and a retired search alone', (t) async {
    await open(t);
    final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer();
    addTearDown(mouse.removePointer);
    Future<void> hover() async {
      await mouse.moveTo(Offset.zero);
      await t.pumpAndSettle();
      await mouse.moveTo(t.getCenter(find.byIcon(Icons.arrow_back_rounded)));
      await t.pump(const Duration(milliseconds: 650));
      await t.pumpAndSettle();
      expect(find.text('返回 · Esc'), findsNothing);
    }

    await t.showKeyboard(field);
    _compose(t);
    await t.pump();
    await hover();
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(t.widget<TextField>(field).controller!.value.composing, const TextRange(start: 0, end: 3));
    expect(closes, 0);
    await t.enterText(field, '番剧');
    await hover();
    final result = showMenu<int>(
      context: t.element(field),
      position: const RelativeRect.fromLTRB(10, 10, 100, 100),
      items: const [PopupMenuItem(value: 1, child: Text('上层菜单'))],
    );
    await t.pumpAndSettle();
    expect(find.text('上层菜单'), findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(find.text('上层菜单'), findsNothing);
    expect(await result, isNull);
    expect(closes, 0);
    expect(t.widget<TextField>(field).controller!.text, '番剧');
    await hover();
    current = false;
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(closes, 0);
    expect(events, isEmpty);
    await t.pumpWidget(const SizedBox());
    await t.pumpAndSettle();
    expect(find.text('返回 · Esc'), findsNothing);
  });

  testWidgets('close names its operation, clears hover on dismissal and leaves clear separate', (t) async {
    await open(t);
    await t.enterText(field, 'Show');
    await t.pump();
    expect(t.widget<Text>(find.text('搜索').first).style?.fontSize, 18);
    final close = find.byIcon(Icons.arrow_back_rounded);
    expect(find.byIcon(Icons.close_rounded), findsNothing);
    final clear = find.byIcon(Icons.clear_rounded);
    expect(t.getSemantics(close).label, '返回');
    expect(t.getSemantics(clear).label, '清空搜索');
    await t.tap(clear);
    await t.pumpAndSettle();
    expect(closes, 0);
    expect(clear, findsNothing);
    final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer();
    addTearDown(mouse.removePointer);
    await mouse.moveTo(t.getCenter(close));
    await t.pump(const Duration(milliseconds: 650));
    await t.pumpAndSettle();
    expect(find.text('返回 · Esc'), findsNothing);
    expect(find.byType(Tooltip), findsNothing);
    await t.tap(close);
    expect(closes, 1);
    await t.pumpWidget(const SizedBox());
    await t.pumpAndSettle();
    expect(find.text('返回 · Esc'), findsNothing);
  });

  testWidgets('changing to local scope revokes late online display immediately', (t) async {
    await open(t);
    await t.enterText(field, '弹幕测试');
    await t.pump();
    await t.tap(find.text('在线搜索'));
    await t.pump();
    expect(player.requests, hasLength(1));
    await t.tap(find.text('片源'));
    await t.pump();
    expect(player.aborted, ['弹幕测试']);
    player.requests.single.complete(const [
      BangumiSubjectCandidate(id: 12, name: 'Old', nameCn: '迟到结果'),
    ]);
    await t.pump();
    await t.tap(find.text('综合'));
    await t.pump();
    expect(find.text('迟到结果'), findsNothing);
    expect(find.text('弹幕测试'), findsWidgets);
    expect(player.requests, hasLength(1));
  });

  testWidgets('only six primary groups, series owns all three scopes without dispatch', (t) async {
    await open(t);
    expect(find.text('在线'), findsNothing);
    for (final group in ['综合', '番剧', '观看记录', '片源', '设置', '命令']) {
      expect(find.text(group), findsOneWidget);
    }
    await t.enterText(field, 'Emby');
    await t.tap(find.text('番剧'));
    await t.pump();
    for (final scope in ['在线目录', '播放来源', '仅本地']) {
      await t.tap(find.text(scope));
      await t.pump();
      expect(field, findsOneWidget);
    }
    await t.tap(find.text('片源'));
    await t.pump();
    await t.tap(find.text('片源 · Emby 家庭库'));
    expect(player.requests, isEmpty);
    expect(events, ['emby']);
  });

  testWidgets('empty comprehensive entry bounds the suggestions, typing searches every row', (t) async {
    entries = [for (var i = 0; i < 100; i++) _series('$i', 'Show $i')];
    await open(t);
    expect(find.byType(PaletteSearchRow).evaluate().length, lessThanOrEqualTo(6));
    await t.enterText(field, 'Show 99');
    await t.pump();
    expect(find.text('Show 99'), findsWidgets);
    expect(player.requests, isEmpty);
  });

  testWidgets('catalog failure keeps local matches and exposes explicit retry', (t) async {
    await open(t);
    await t.enterText(field, '弹幕测试');
    await t.pump();
    await t.tap(find.text('在线搜索'));
    player.requests.single.completeError(StateError('unavailable'));
    await t.pump();
    expect(find.byType(PaletteSearchRow), findsWidgets);
    expect(find.text('在线搜索失败，请重试'), findsOneWidget);
    await t.tap(find.text('重试'));
    await t.pump();
    expect(player.requests, hasLength(2));
    player.requests.last.complete([]);
    await t.pump();
    expect(t.takeException(), isNull);
  });

  testWidgets('one embedded editor, groups, Tab and Ctrl+K preserve query', (tester) async {
    await open(tester);
    final state = key.currentState;
    expect(field, findsOneWidget);
    expect(find.descendant(of: find.byType(WorkspaceSearchPage),
        matching: find.byType(ModalBarrier)), findsNothing);
    expect(find.text('番剧 · 正在追的番剧'), findsOneWidget);
    expect(find.text('发现 / 在线番剧'), findsOneWidget);
    expect(find.text('播放来源设置（导入规则/仓库）'), findsOneWidget);
    await tester.tap(find.text('片源'));
    await tester.pump();
    expect(find.text('番剧 · 正在追的番剧'), findsNothing);
    await tester.enterText(field, 'Emby');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(editing(tester), isFalse);
    await _ctrlK(tester);
    await _ctrlK(tester);
    expect(key.currentState, same(state));
    expect(editing(tester), isTrue);
    expect(tester.widget<TextField>(field).controller!.text, 'Emby');
    await tester.tap(find.text('片源 · Emby 家庭库'));
    await tester.pump();
    expect(events, ['emby']);
    expect(player.requests, isEmpty);
    expect(closes, 0);
  });

  testWidgets('composing cannot select, close or submit, committed Enter fires once', (tester) async {
    await open(tester);
    await tester.showKeyboard(field);
    _compose(tester);
    await tester.pump();
    for (final key in [LogicalKeyboardKey.arrowDown, LogicalKeyboardKey.enter,
        LogicalKeyboardKey.numpadEnter, LogicalKeyboardKey.escape, LogicalKeyboardKey.space]) {
      await tester.sendKeyEvent(key);
    }
    await _ctrlK(tester);
    expect(events, isEmpty);
    expect(closes, 0);
    expect(player.requests, isEmpty);
    await tester.enterText(field, '正在追的番剧');
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(events, ['a']);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    expect(closes, 1);
  });

  testWidgets('arrow wrap scrolls lazy results and return consumes precise location', (tester) async {
    entries = [for (var i = 0; i < 300; i++) _series('$i', 'Animation #$i')];
    await open(tester);
    await tester.enterText(field, 'Animation');
    await tester.pump();
    expect(find.text('Animation #299'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(find.text('Animation #299').hitTestable(), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.numpadEnter);
    await tester.pump();
    expect(events, ['299']);
    location = key.currentState!.leave();
    expect(location!.scrollPx, greaterThan(0));
    expect(location!.point!.rowKey, 'series:299');
    expect(actions.takeReturnPoint(), isNull);
    expect(key.currentState!.leave(), isNull);
    await tester.pumpWidget(const SizedBox());
    await open(tester);
    expect(find.text('Animation #299').hitTestable(), findsOneWidget);
    expect(tester.widget<TextField>(field).controller!.text, 'Animation');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(find.text('Animation #0').hitTestable(), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(events, ['299', '0']);
  });

  testWidgets('unavailable, stale and empty targets never dispatch', (tester) async {
    entries = [_series('', 'Broken'), _series('ok', 'Enabled')];
    await open(tester);
    expect(find.text('目标不可用'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    current = false;
    await tester.tap(find.text('Enabled'));
    current = true;
    final oldTap = tester.widgetList<PaletteSearchRow>(find.byType(PaletteSearchRow)).last.onOpen!;
    version++;
    entries = [_series('rebound', 'Enabled')];
    await open(tester);
    oldTap();
    await tester.enterText(field, 'zzzz-nothing-zzzz');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(find.textContaining('没有匹配的结果'), findsOneWidget);
    expect(events, isEmpty);
    expect(player.requests, isEmpty);
  });

  testWidgets('typing reuses history terms only inside one mixed snapshot', (t) async {
    _SnapshotRows snapshot(String label) => _SnapshotRows((
      rowKey: 'shared', workId: 'w', season: 2, episodeKey: 'ep', episodeNumber: 1,
      online: false, locator: null, sources: const [],
      revision: 1, sourceRevision: 'rev', title: label, detail: 'episode',
      rawQuery: 'foo-bar', at: DateTime(2026), positionMs: 4, durationMs: 80,
      completed: false, disabledReason: null, open: () async { events.add(label); },
    ));
    final first = snapshot('Example 1');
    history = [(period: HistoryPeriod.today, rows: first)];
    await open(t);
    await t.enterText(field, 'fo');
    await t.pump();
    expect(first.reads, greaterThan(0));
    first.reads = 0;
    await t.enterText(field, 'foobar');
    await t.pump();
    expect(find.text('Example 1'), findsOneWidget);
    expect(first.reads, 0);
    version++;
    await open(t);
    expect(first.reads, greaterThan(0));
    history = [(period: HistoryPeriod.today, rows: snapshot('Example 2'))];
    await open(t);
    expect(find.text('Example 1'), findsNothing);
    await t.tap(find.text('Example 2'));
    await t.pump();
    expect(events, ['Example 2']);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('history action captures stable return point before leaving', (tester) async {
    final now = DateTime(2026, 1, 2);
    final WorkspaceHistoryRow row = (
      rowKey: 'history-1', workId: 'w', season: 2, episodeKey: 'ep', episodeNumber: 1,
      online: false, locator: '/isolated/Show - 01.mkv', sources: const [],
      revision: 1, sourceRevision: 'revision', title: 'Frieren EP01', detail: '本地视频',
      rawQuery: 'original', at: now, positionMs: 42000, durationMs: 120000,
      completed: false, disabledReason: null, open: () async {
        events.add('resume');
        location = key.currentState!.leave();
      },
    );
    history = historySections([row], now: now);
    await open(tester);
    expect(find.text('Show - 01.mkv · 35%'), findsOneWidget);
    expect(find.textContaining('/isolated'), findsNothing);
    await tester.tap(find.text('Show - 01.mkv · 35%'));
    await tester.pump();
    expect(events, ['resume']);
    expect(location!.point!.rowKey, 'history-1');
    expect(location!.point!.intent, 'resume');
    expect(actions.takeReturnPoint(), isNull);
  });

  testWidgets('explicit online only, edits abort and stale subjects stay out', (tester) async {
    await open(tester);
    await tester.enterText(field, 'search test');
    await tester.pump();
    expect(player.requests, isEmpty);
    await tester.tap(find.text('在线搜索'));
    await tester.pump();
    expect(find.text('正在搜索在线番剧'), findsOneWidget);
    await tester.enterText(field, 'search test 2');
    await tester.pump();
    expect(player.aborted, ['search test']);
    await tester.tap(find.text('在线搜索'));
    await tester.pump();
    const item = BangumiSubjectCandidate(id: 2, name: 'Beta', nameCn: '有效条目');
    player.requests.last.complete([item]);
    await tester.pump();
    player.requests.first.complete(const [
      BangumiSubjectCandidate(id: 1, name: 'Alpha', nameCn: '过期条目'),
    ]);
    await tester.pump();
    expect(find.text('过期条目'), findsNothing);
    await tester.tap(find.text('有效条目'));
    expect(events, [same(item)]);
  });

  testWidgets('online timeout permits retry and unmount aborts it', (tester) async {
    await open(tester);
    await tester.enterText(field, 'zzz');
    await tester.pump();
    await tester.tap(find.text('在线搜索'));
    await tester.pump(const Duration(seconds: 16));
    await tester.pump();
    expect(find.text('在线搜索超时，请重试'), findsOneWidget);
    expect(player.aborted, ['zzz']);
    await tester.tap(find.text('在线搜索'));
    await tester.pump();
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    expect(player.aborted, ['zzz', 'zzz']);
    player.requests.last.complete([]);
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('playback host rebuild preserves the selected command by ID', (tester) async {
    Future<void> rebuild() async {
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: CommandPaletteOverlay(
        entries: entries, onSelected: events.add, onClose: () => closes++,
      ))));
      await tester.pump();
    }

    await rebuild();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    entries = [_series('new', 'New'), ...entries];
    await rebuild();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(events, [entries[2]]);
    expect(closes, 1);
  });

  testWidgets('playback modal owns IME and repeat keys without dispatch', (tester) async {
    player.mediaVisible = true;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: CommandPaletteOverlay(
      entries: entries, onSelected: events.add, onClose: () => closes++,
    ))));
    await tester.pump();
    await tester.showKeyboard(field);
    _compose(tester);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _ctrlK(tester);
    expect(closes, 0);
    await tester.enterText(field, 'Emby');
    await tester.pump();
    await _ctrlK(tester);
    expect(events, isEmpty);
    expect(closes, 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    expect(closes, 1);
  });
}
