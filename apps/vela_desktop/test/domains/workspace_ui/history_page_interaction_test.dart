import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/ui/shell/workspace_shell/workspace_history_and_labels.dart';
import 'package:vela_desktop/src/ui/workspace/history/workspace_history_page.dart';
import 'package:vela_desktop/src/ui/workspace/history/history_thumbnail.dart';

WorkspaceHistoryRow _row(
  int n, {
  String? title,
  String? work = 'series',
  DateTime? at,
  int? duration = 1000,
  bool done = false,
  bool online = false,
  String? reason,
  Future<void> Function()? play,
}) => (
  rowKey: 'row-$n',
  workId: work,
  season: 2,
  episodeKey: 'ep-$n',
  episodeNumber: n,
  online: online,
  locator: null,
  sources: const [],
  revision: 7,
  sourceRevision: null,
  title: title ?? '作品 $n',
  detail: online ? '第 $n 集 · 100%' : '第 $n 集',
  rawQuery: 'private-file-$n',
  at: at ?? DateTime(2020, 1, 1, 0, 0, -n),
  positionMs: 999,
  durationMs: duration,
  completed: done,
  disabledReason: reason,
  open: reason == null ? play ?? () async => fail('unexpected open') : null,
);

Widget _page(
  Future<List<WorkspaceHistoryRow>> Function() load, {
  Object binding = 'p1',
  int revision = 1,
  bool active = true,
  bool mounted = true,
  VoidCallback? back,
  Future<void> Function()? Function(WorkspaceHistoryRow)? details,
  double scale = 1,
}) => MaterialApp(
  home: Scaffold(
    body: Builder(builder: (context) => MediaQuery(
      data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
      child: mounted ? WorkspaceHistoryPage(
        binding: binding,
        revision: revision,
        load: load,
        active: active,
        lookup: (_) async => fail('unsupported thumbnail lookup'),
        detailsFor: details ?? (_) => null,
        onBack: back ?? () => fail('unexpected back'),
      ) : const SizedBox.shrink(),
    )),
  ),
);

Future<void> _show(WidgetTester tester, Widget page) async {
  await tester.pumpWidget(page);
  await tester.pumpAndSettle();
}

Finder _in(int row, String label) =>
    find.descendant(of: find.byKey(ValueKey('row-$row')), matching: find.text(label));

void main() {
  testWidgets('local dates, season, same title, explicit completion and unknown duration', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1060, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final now = DateTime.now();
    final rows = [
      _row(1, at: now, title: '同一部'),
      _row(2, at: DateTime(now.year, now.month, now.day - 1, 12),
          title: '同一部', duration: null, online: true),
      _row(3, at: DateTime(now.year - 1, 2, 18, 7, 4), done: true),
    ];
    await _show(tester, _page(() async => rows));
    for (final label in ['今天', '昨天', '更早', '${now.year - 1}-02-18  07:04']) {
      expect(find.text(label), findsOneWidget);
    }
    expect(find.text('同一部'), findsNWidgets(2));
    expect(find.byType(HistoryThumbnail), findsNWidgets(3));
    expect(_in(1, '第 2 季 · 第 1 集'), findsOneWidget);
    expect(_in(1, '99%'), findsOneWidget);
    expect(_in(2, '进度未知'), findsOneWidget);
    expect(find.textContaining('100%'), findsNothing);
    expect(_in(3, '已看完'), findsOneWidget);
    expect(_in(3, '重新观看'), findsOneWidget);
    expect(find.textContaining('private-file'), findsNothing);
  });

  testWidgets('empty, error and retry stay distinct, back via Esc and pointer', (tester) async {
    var attempts = 0, returns = 0;
    await _show(tester, _page(() async {
      if (++attempts == 1) throw StateError('private');
      return [];
    }, back: () => returns++));
    expect(find.text('未能读取观看历史'), findsOneWidget);
    expect(find.text('暂无观看历史'), findsNothing);
    await tester.tap(find.byTooltip('重试'));
    await tester.pumpAndSettle();
    expect(find.text('暂无观看历史'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.tap(find.byTooltip('返回'));
    expect(returns, 2);
    expect(attempts, 2);
  });

  testWidgets('narrow scaled layout reveals the complete title and disabled reason', (tester) async {
    await tester.binding.setSurfaceSize(const Size(416, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final title = List.filled(15, '同一部作品的很长的名字').join();
    var opened = 0;
    await _show(tester, _page(() async => [
      _row(1, title: title, reason: '本地文件不可用'),
      _row(2, work: null, reason: '暂无可用片源'),
    ], scale: 1.6, details: (row) => () async { opened++; }));
    await tester.tap(_in(1, '无法播放'));
    await tester.tap(_in(2, '查看详情'));
    expect(opened, 0);
    await tester.tap(_in(1, '查看详情'));
    await tester.pumpAndSettle();
    expect(opened, 1);
    await tester.tap(find.text(title));
    await tester.pumpAndSettle();
    expect(find.textContaining(title), findsNWidgets(2));
    final full = tester.widgetList<Text>(find.textContaining(title)).singleWhere((t) => t.maxLines == null);
    expect(full.data, contains('本地文件不可用'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('refresh retains evidence without permitting superseded actions', (tester) async {
    var opens = 0;
    final obsolete = Completer<List<WorkspaceHistoryRow>>();
    await _show(tester, _page(() async => [_row(1, play: () async { opens++; })]));
    await _show(tester, _page(() => obsolete.future, revision: 2));
    expect(find.text('作品 1'), findsOneWidget);
    await tester.tap(_in(1, '继续观看'));
    expect(opens, 0);
    await _show(tester, _page(() async => [_row(2)], revision: 3));
    obsolete.complete([_row(3)]);
    await tester.pumpAndSettle();
    expect(find.text('作品 2'), findsOneWidget);
    expect(find.text('作品 3'), findsNothing);
    final changed = Completer<List<WorkspaceHistoryRow>>();
    await _show(tester, _page(() => changed.future, binding: 'p2'));
    expect(find.text('作品 2'), findsNothing);
    expect(find.text('正在读取…'), findsOneWidget);
    await tester.pump(const Duration(seconds: 15));
    expect(find.text('未能读取观看历史'), findsOneWidget);
    changed.complete([_row(4)]);
    await tester.pumpAndSettle();
    expect(find.text('作品 4'), findsNothing);
  });

  testWidgets('repeat activation dispatches once and a failed open restores Enter', (tester) async {
    final pending = Completer<void>();
    var opens = 0;
    await _show(tester, _page(() async => [_row(1, play: () async {
      if (++opens == 1) await pending.future;
    })]));
    await tester.tap(_in(1, '继续观看'));
    await tester.tap(_in(1, '继续观看'));
    await tester.pump();
    expect(opens, 1);
    pending.completeError(StateError('internal locator'));
    await tester.pumpAndSettle();
    expect(find.text('未能打开，请检查片源后重试'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(opens, 2);
  });

  testWidgets('lazy return after unmount restores pointer target, offset and keyboard navigation',
      (tester) async {
    final calls = <int>[];
    final rows = List.generate(100, (i) => _row(i + 1));
    Widget page({bool mounted = true}) => _page(() async => rows, mounted: mounted,
        details: (row) => () async { calls.add(row.episodeNumber!); });
    await _show(tester, page());
    expect(find.byType(HistoryThumbnail).evaluate().length, lessThan(20));
    ScrollPosition position() => tester.state<ScrollableState>(
        find.descendant(of: find.byType(ListView), matching: find.byType(Scrollable)).first).position;
    position().jumpTo(1850);
    await tester.pumpAndSettle();
    final offset = position().pixels;
    await tester.tap(_in(19, '查看详情'));
    expect(calls, [19]);
    await _show(tester, page(mounted: false));
    await _show(tester, page());
    expect(position().pixels, closeTo(offset, .01));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(calls, [19, 19]);
    for (var i = 0; i < 8; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
    }
    expect(position().pixels, greaterThan(offset));
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(calls, [19, 19, 27]);
  });

  testWidgets('return to a reordered unavailable row focuses its disclosure, not a replacement',
      (tester) async {
    var plays = 0;
    var rows = [_row(1, play: () async { plays++; }), _row(2)];
    Widget page(bool active) => _page(() async => rows, active: active);
    await _show(tester, page(true));
    await tester.tap(_in(1, '继续观看'));
    await _show(tester, page(false));
    rows = [_row(2), _row(1, reason: '本地文件不可用', at: DateTime(2018))];
    await _show(tester, page(true));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.textContaining('作品 1'), findsNWidgets(2));
    expect(plays, 1);
  });

  testWidgets('missing return target falls back to back, disposal drops pending read', (tester) async {
    var backs = 0;
    var rows = [_row(1, play: () async {})];
    Widget page(bool active) => _page(() async => rows, active: active, back: () => backs++);
    await _show(tester, page(true));
    await tester.tap(_in(1, '继续观看'));
    await _show(tester, page(false));
    rows = [_row(2)];
    await _show(tester, page(true));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(backs, 1);
    final pending = Completer<List<WorkspaceHistoryRow>>();
    await _show(tester, _page(() => pending.future, revision: 2));
    await tester.pumpWidget(const SizedBox.shrink());
    pending.completeError(StateError('disposed'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
