import 'dart:async';
import 'dart:ui' show ImageByteFormat, PointerDeviceKind;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/shell/workspace_shell/workspace_history_and_labels.dart';
import 'package:vela_desktop/src/ui/workspace/history/workspace_history_page.dart';
import 'package:vela_desktop/src/ui/workspace/history/history_thumbnail.dart';

WorkspaceHistoryRow _row(
  int n, {
  String? title,
  String? work = 'series',
  DateTime? at,
  int? duration = 1000,
  int position = 999,
  bool done = false,
  bool online = false,
  bool direct = false,
  String? reason,
  Future<void> Function()? play,
}) => (
  rowKey: 'row-$n',
  workId: work,
  season: 2,
  episodeKey: 'ep-$n',
  episodeNumber: n,
  online: online,
  locator: direct ? 'file-$n.mp4' : null,
  sources: const [],
  revision: direct ? null : 7,
  sourceRevision: null,
  title: title ?? '作品 $n',
  detail: online ? '第 $n 集 · 100%' : '第 $n 集',
  rawQuery: 'private-file-$n',
  at: at ?? DateTime(2020, 1, 1, 0, 0, -n),
  positionMs: position,
  durationMs: duration,
  completed: direct && !done ? null : done,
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
  bool system = false,
}) => MaterialApp(
  home: Scaffold(
    body: Builder(builder: (context) => MediaQuery(
      data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale), disableAnimations: system),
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

ScrollPosition _pos(WidgetTester t) => t.widget<ListView>(find.byType(ListView)).controller!.position;
Finder _in(int row, String label) =>
    find.descendant(of: find.byKey(ValueKey('row-$row')), matching: find.text(label));

void main() {
  for (final theme in VelaSurfaceTheme.values) {
    testWidgets('history resume ink survives a real hover on $theme', (t) async {
      final tokens = VelaVisualTokens.fromPreferences(AppearancePreferences(surfaceTheme: theme));
      final boundary = GlobalKey();
      var plays = 0;
      await _show(t, RepaintBoundary(key: boundary, child: VelaAppearanceScope(
        tokens: tokens,
        child: _page(() async => [_row(1, play: () async { plays++; })]),
      )));
      final label = _in(1, '继续观看');
      final action = find.ancestor(of: label, matching: find.byType(InkWell)).first;
      final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer();
      addTearDown(mouse.removePointer);
      await mouse.moveTo(t.getCenter(action));
      await t.pumpAndSettle();
      final rect = t.getRect(action);
      final image = (boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary)
          .toImageSync();
      final data = await t.runAsync(() => image.toByteData(format: ImageByteFormat.rawRgba));
      final off = 4 * (rect.center.dy.floor() * image.width + rect.left.floor() + 6);
      image.dispose();
      final bg = Color.fromARGB(data!.getUint8(off + 3), data.getUint8(off),
          data.getUint8(off + 1), data.getUint8(off + 2));
      final fg = t.widget<Text>(label).style!.color!;
      final a = bg.computeLuminance() + 0.05, b = fg.computeLuminance() + 0.05;
      final contrast = a > b ? a / b : b / a;
      debugPrint('history hover $theme bg=$bg fg=$fg ratio=$contrast rect=$rect');
      expect(fg, tokens.onActionAccentColor);
      if (tokens.isLight) expect(contrast, greaterThanOrEqualTo(4.5));
      await t.tap(action);
      await t.pumpAndSettle();
      expect(plays, 1);
    });
  }

  testWidgets('narrow history actions hit separate targets with enlarged text', (t) async {
    await t.binding.setSurfaceSize(const Size(360, 640));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final actions = <String>[];
    await _show(t, _page(() async => [
      _row(1, title: '长标题' * 60, play: () async { actions.add('play'); }),
    ], details: (_) => () async { actions.add('details'); }, scale: 1.5));
    final details = _in(1, '查看详情'), play = _in(1, '继续观看');
    for (final target in [details, play]) {
      final ink = find.ancestor(of: target, matching: find.byType(InkWell)).first;
      final box = t.renderObject<RenderBox>(ink);
      final extent = box.localToGlobal(box.size.bottomRight(Offset.zero)) -
          box.localToGlobal(Offset.zero);
      debugPrint('narrow history target=$extent');
      expect(extent.dy, greaterThanOrEqualTo(32));
      await t.tap(target);
      await t.pumpAndSettle();
    }
    expect(actions, ['details', 'play']);
  });

  testWidgets('direct history restart preserves the actual bookmark and open action', (t) async {
    var opened = 0;
    await _show(t, _page(() async => [
      _row(1, direct: true, position: 8999, duration: 9000, play: () async { opened++; }),
      _row(2, direct: true, position: 8958, duration: 9000),
    ]));
    for (final i in [1, 2]) {
      expect(_in(i, '99%'), findsOneWidget);
      expect(_in(i, '从头播放'), findsOneWidget);
    }
    expect(find.text('已看完'), findsNothing);
    await t.tap(_in(1, '从头播放'));
    await t.pumpAndSettle();
    expect(opened, 1);
  });

  testWidgets('direct history restart follows short and feature thresholds exactly', (t) async {
    for (final (duration, threshold) in [(9000, 8820), (30000, 29400), (120000, 105000)]) {
      await _show(t, _page(() async => [
        _row(1, direct: true, duration: duration, position: threshold - 1),
        _row(2, direct: true, duration: duration, position: threshold),
      ], revision: duration));
      expect(_in(1, '继续观看'), findsOneWidget);
      expect(_in(2, '从头播放'), findsOneWidget);
    }
  });

  testWidgets('direct history restart excludes logical, online, unknown and unavailable rows', (t) async {
    await _show(t, _page(() async => [
      _row(1), _row(2, direct: true, online: true), _row(3, direct: true, duration: null),
      _row(4, direct: true, reason: '本地文件不可用'), _row(5, done: true),
    ]));
    for (final i in [1, 2, 3]) {
      expect(_in(i, '继续观看'), findsOneWidget);
    }
    expect(_in(4, '无法播放'), findsOneWidget);
    expect(_in(5, '重新观看'), findsOneWidget);
    expect(find.text('从头播放'), findsNothing);
  });

  testWidgets('same season uses 48x72 posters and independent text-column progress', (t) async {
    await _show(t, _page(() async => [
      _row(1, position: 160), _row(11, position: 20),
    ]));
    final rowPosters = find.byType(HistoryThumbnail);
    expect(rowPosters, findsNWidgets(2));
    for (final (index, episode, percent) in [(0, 1, 16), (1, 11, 2)]) {
      final poster = rowPosters.at(index);
      final bar = find.descendant(
        of: find.byKey(ValueKey('row-$episode')), matching: find.byType(LinearProgressIndicator),
      );
      debugPrint('history E$episode slot=${t.getSize(poster)} '
          'poster=${t.getRect(poster)} progress=${t.getRect(bar)}');
      expect(t.getSize(poster), const Size(48, 72));
      expect(t.getTopLeft(bar).dx, greaterThan(t.getTopRight(poster).dx));
      expect(t.getTopLeft(bar).dx, t.getTopLeft(_in(episode, '作品 $episode')).dx);
      expect(t.widget<LinearProgressIndicator>(bar).value, percent / 100);
      expect(_in(episode, '$percent%'), findsOneWidget);
    }
    await t.tap(_in(1, '作品 1'));
    await t.pumpAndSettle();
    expect(t.widgetList<LinearProgressIndicator>(find.byType(LinearProgressIndicator))
        .map((bar) => bar.value), [.16, .02]);
    expect(t.takeException(), isNull);
  });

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

  testWidgets('back has a spoken name and no duplicate hover overlay', (tester) async {
    var count = 0;
    await _show(tester, _page(() async => [], back: () => count++));
    final arrow = find.byIcon(Icons.arrow_back_rounded);
    expect(tester.getSemantics(arrow).label, '返回');
    expect(tester.getSemantics(arrow).flagsCollection.isButton, isTrue);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer();
    addTearDown(mouse.removePointer);
    await mouse.moveTo(tester.getCenter(arrow));
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(find.text('返回'), findsNothing);
    expect(find.byTooltip('返回'), findsNothing);
    await tester.tap(arrow);
    await tester.pumpAndSettle();
    expect(count, 1);
  });

  testWidgets('empty, error and retry stay distinct, back via Esc and pointer', (tester) async {
    var attempts = 0, returns = 0;
    await _show(tester, _page(() async {
      if (++attempts == 1) throw StateError('private');
      return [];
    }, back: () => returns++));
    expect(find.text('未能读取观看历史'), findsOneWidget);
    expect(find.text('暂无观看历史'), findsNothing);
    expect(tester.getSemantics(find.byIcon(Icons.refresh_rounded)).label, '重试');
    await tester.tap(find.byIcon(Icons.refresh_rounded));
    await tester.pumpAndSettle();
    expect(find.text('暂无观看历史'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.tap(find.bySemanticsLabel('返回'));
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

  for (final path in ['resume', 'details', 'insert', 'scroll']) {
    testWidgets('restore visible history control after $path', (t) async {
      final calls = <int>[];
      final rows = List.generate(80, (i) => _row(i + 1, play: () async { calls.add(i + 1); }));
      Widget page({bool show = true}) => _page(() async => rows, mounted: show,
          details: (row) => () async { calls.add(-row.episodeNumber!); });
      await _show(t, page());
      _pos(t).jumpTo(1056);
      await t.pumpAndSettle();
      final label = _in(13, path == 'resume' ? '继续观看' : '查看详情');
      final node = Focus.of(t.element(find.ancestor(of: label, matching: find.byType(InkWell)).first));
      node.requestFocus();
      await t.pumpAndSettle();
      expect(node.hasFocus, isTrue);
      final y = t.getTopLeft(label).dy;
      await _show(t, page(show: false));
      await _show(t, page());
      if (path == 'insert' || path == 'scroll') {
        final pending = Completer<List<WorkspaceHistoryRow>>();
        await _show(t, _page(() => pending.future, revision: 2,
            details: (row) => () async { calls.add(-row.episodeNumber!); }));
        if (path == 'scroll') _pos(t).jumpTo(2116);
        pending.complete([_row(-2), _row(-1), ...rows]);
        await t.pumpAndSettle();
      }
      expect(calls, isEmpty);
      expect(t.getTopLeft(path == 'scroll' ? _in(23, '查看详情') : label).dy, closeTo(y, .01));
      if (path != 'scroll') {
        await t.sendKeyEvent(LogicalKeyboardKey.enter);
        await t.pumpAndSettle();
        expect(calls, [path == 'resume' ? 13 : -13]);
      }
    });
  }
  for (final scenario in ['search', 'reorder', 'missing', 'profile', 'back', 'late',
    'pending', 'failed', 'pendingProfile', 'pendingBack']) {
    testWidgets('history viewport after sidebar search: $scenario', (t) async {
      final rows = List.generate(4097, (i) => _row(i + 1));
      var backs = 0;
      Widget page({bool mounted = true, String binding = 'p1', int revision = 1}) =>
          _page(() async => rows, mounted: mounted, binding: binding, revision: revision,
              back: () => backs++);
      await _show(t, page());
      _pos(t).jumpTo(1850);
      await t.pumpAndSettle();
      final row = find.byKey(const ValueKey('row-19'));
      final before = t.getTopLeft(row).dy;
      final waiting = scenario.startsWith('pending') || scenario == 'failed';
      final read = Completer<List<WorkspaceHistoryRow>>();
      if (waiting) {
        await _show(t, _page(() => read.future, revision: 2, back: () => backs++));
        if (scenario == 'failed') { read.completeError(StateError('offline')); await t.pumpAndSettle(); }
        await t.tap(_in(19, '继续观看'));
      }
      if (scenario == 'back' || scenario == 'pendingBack') {
        await t.tap(find.byIcon(Icons.arrow_back_rounded).first);
        await t.pumpAndSettle();
        expect(backs, 1);
      }
      await _show(t, page(mounted: false));
      if (waiting && !read.isCompleted) read.complete([_row(5000)]);
      if (scenario == 'late') {
        await t.pumpWidget(_page(() => read.future));
        await t.pump();
        await _show(t, page(revision: 2));
        read.complete([_row(5000)]);
        await t.pumpAndSettle();
        expect(find.text('作品 5000'), findsNothing);
      } else {
        if (scenario == 'reorder') rows.insert(0, _row(6000, at: DateTime(2021)));
        if (scenario == 'missing') rows.removeRange(0, 30);
        await _show(t, page(binding: ['profile', 'pendingProfile'].contains(scenario) ? 'p2' : 'p1', revision: 2));
      }
      if (['back', 'profile', 'missing', 'pendingBack', 'pendingProfile'].contains(scenario)) {
        expect(_pos(t).pixels, 0);
      } else {
        expect(t.getTopLeft(row).dy, closeTo(before, .01));
        if (scenario != 'reorder') expect(_pos(t).pixels, closeTo(1850, .01));
        expect(find.byType(HistoryThumbnail).evaluate().length, lessThan(20));
        expect(t.widget<IconButton>(find.byType(IconButton).first).focusNode!.hasFocus, isTrue);
        expect(backs, 0);
      }
    });
  }

  testWidgets('lazy return after unmount restores pointer target, offset and keyboard navigation',
      (tester) async {
    final calls = <int>[];
    final rows = List.generate(100, (i) => _row(i + 1));
    Widget page({bool mounted = true}) => _page(() async => rows, mounted: mounted,
        details: (row) => () async { calls.add(row.episodeNumber!); });
    await _show(tester, page());
    expect(find.byType(HistoryThumbnail).evaluate().length, lessThan(20));
    _pos(tester).jumpTo(1850);
    await tester.pumpAndSettle();
    final offset = _pos(tester).pixels;
    await tester.tap(_in(19, '查看详情'));
    expect(calls, [19]);
    await _show(tester, page(mounted: false));
    await _show(tester, page());
    expect(_pos(tester).pixels, closeTo(offset, .01));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(calls, [19, 19]);
    for (var i = 0; i < 8; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
    }
    expect(_pos(tester).pixels, greaterThan(offset));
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

  testWidgets('disclosure reverses in place, switches rows and respects a motion change',
      (t) async {
    final rows = List.generate(120, (i) => _row(i, title: 'Title-$i;'));
    Widget page({bool reduced = false, bool active = true}) => VelaAppearanceScope(
      tokens: VelaVisualTokens.fromPreferences(
          AppearancePreferences.defaults.copyWith(reduceMotion: reduced)),
      child: _page(() async => rows, active: active),
    );
    await _show(t, page());
    Finder title(int i) => find.text('Title-$i;');
    Finder extra(int i) => find.textContaining('Title-$i;   ');
    Finder row(int i) => find.byKey(ValueKey('row-$i'));
    double angleCos(int i) {
      final arrow = find.descendant(of: row(i), matching: find.byWidgetPredicate(
        (w) => w is Icon && (w.icon == Icons.expand_more || w.icon == Icons.expand_less),
      ));
      final box = t.renderObject<RenderBox>(arrow.first);
      final matrix = box.getTransformTo(t.renderObject(row(i)));
      return matrix.entry(0, 0) / matrix.getMaxScaleOnAxis();
    }
    double fade(int i) => t.widget<FadeTransition>(find.descendant(
      of: row(i), matching: find.byType(FadeTransition),
    ).first).opacity.value;
    final collapsed = t.getRect(row(0));
    final target = t.getRect(title(0));
    await t.tap(title(0));
    await t.pump();
    final opened = t.getRect(row(0));
    await t.pump(const Duration(milliseconds: 50));
    final before = angleCos(0);
    debugPrint('opening cos=$before closed=$collapsed open=$opened');
    expect(before, inExclusiveRange(-.999, .999));
    expect(fade(0), inExclusiveRange(0, 1));
    expect(opened.height, greaterThan(collapsed.height));
    expect(t.getRect(row(0)), opened);
    await t.tap(title(0));
    await t.pump();
    expect(angleCos(0), closeTo(before, .001));
    await t.pump(const Duration(milliseconds: 20));
    expect(angleCos(0), greaterThan(before));
    await t.tap(title(0));
    await t.pump();
    await t.pumpAndSettle();
    expect(angleCos(0), closeTo(-1, .001));
    expect(fade(0), 1);
    expect(t.getRect(title(0)), target);
    await t.tap(title(1));
    await t.pump();
    expect(extra(0), findsNothing);
    expect(t.getRect(row(0)), collapsed);
    await t.pump(const Duration(milliseconds: 45));
    expect(fade(1), inExclusiveRange(0, 1));
    await t.pumpWidget(page(reduced: true));
    expect(fade(1), 1);
    expect(angleCos(1), closeTo(-1, .001));
    await t.tap(title(1));
    await t.pump();
    expect(extra(1), findsNothing);
    expect(angleCos(1), closeTo(1, .001));
    await t.pumpWidget(page());
    await t.tap(title(1));
    await t.pump();
    await t.pump(const Duration(milliseconds: 60));
    await t.tap(title(1));
    await t.pump();
    await t.pumpWidget(page(active: false));
    await t.pumpWidget(page());
    await t.pumpAndSettle();
    expect(extra(1), findsNothing);
    expect(t.takeException(), isNull);
    expect(t.binding.transientCallbackCount, 0);
  });

  testWidgets('system disabled disclosure updates in one frame at narrow width', (t) async {
    await t.binding.setSurfaceSize(const Size(460, 540));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await _show(t, _page(() async => [_row(1, title: 'Long title 1')], system: true));
    final title = find.text('Long title 1');
    final extra = find.textContaining('Long title 1   ');
    await t.tap(title);
    await t.pump();
    expect(extra, findsOneWidget);
    final fades = t.widgetList<FadeTransition>(find.ancestor(
      of: extra, matching: find.byType(FadeTransition),
    ));
    for (final fade in fades) {
      expect(fade.opacity.value, 1);
    }
    await t.tap(title);
    await t.pump();
    expect(extra, findsNothing);
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
  });
}
