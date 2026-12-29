import 'dart:async';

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
    expect(find.text('Show - 01.mkv'), findsOneWidget);
    expect(find.textContaining('/isolated'), findsNothing);
    await tester.tap(find.text('Show - 01.mkv'));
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
