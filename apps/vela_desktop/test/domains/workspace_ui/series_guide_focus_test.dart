import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/series_guide_binding.dart';
import 'package:vela_desktop/src/ui/workspace/series_guide_view.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_source_snapshot_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_sidebar.dart';

import '../catalog_metadata/fixtures/series_graph_response.dart' show reply, root;
import '../../stream_f1_v112_test.dart' show source;

Future<void> seedGuideSource(WidgetTester t, SqliteLibraryRepository repo) async {
  final rule = source('guide');
  final snapshot = StreamRuleBindingSnapshot(autoSelectSource: true, rules: [
    StreamRuleStoredRule(document: rule.document, enabled: true, compiled: rule),
  ]);
  final binding = StreamSourceSnapshotBinding(repositoryResolver: () async => repo);
  expect(await t.runAsync(() => binding.writeRuleSnapshot(snapshot.toJsonString())), isTrue);
}

Future<void> pumpGuideUntil(WidgetTester t, bool Function() ready) async {
  for (int i = 0; i < 100 && !ready(); i++) {
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await t.pump(const Duration(milliseconds: 50));
  }
  expect(ready(), isTrue);
  await t.pumpAndSettle();
}

void testGuideWithDatabase(String description,
    Future<void> Function(WidgetTester, SqliteLibraryRepository) run) {
  testWidgets(description, (t) async {
    final dir = Directory.systemTemp.createTempSync('guide-scope-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final repo = (await t.runAsync(() => SqliteLibraryRepository.open(
      VelaDataDir.resolve({'LOCALAPPDATA': dir.path}),
    )))!;
    try {
      await run(t, repo);
    } finally {
      // Drain the read queue in the same fake clock even on an assertion failure.
      await t.pumpWidget(const SizedBox());
      var closed = false;
      unawaited(repo.close().then((_) => closed = true));
      await pumpGuideUntil(t, () => closed);
    }
  });
}

void main() {
  final work = SeriesGuideWork(id: 'w', title: '夏', seriesId: 's');
  final scope = SeriesGuideScope(SeriesGuideScopeKind.work, 'w');
  final document = SeriesGuideDocument(
    version: 1,
    works: [work],
    segments: [
      SeriesGuideSegment(
        id: 'a',
        workId: 'w',
        episode: LogicalEpisodeKey('w', 'e1'),
      ),
      SeriesGuideSegment(
        id: 'b',
        workId: 'w',
        episode: LogicalEpisodeKey('w', 'e2'),
        order: 1,
      ),
    ],
  );
  final tokens = VelaVisualTokens.fromPreferences(
    const AppearancePreferences(
      surfaceTheme: VelaSurfaceTheme.chromaticLight,
      reduceMotion: true,
    ),
  );
  Widget host(Widget guide) => MaterialApp(
    home: VelaAppearanceScope(
      tokens: tokens,
      child: Scaffold(body: guide),
    ),
  );
  Finder key(String suffix) => find.byKey(ValueKey('series-guide-$suffix'));
  Finder by(String name) => find.byKey(ValueKey(name));
  bool focusedInside(Finder target) {
    final element = target.evaluate().single;
    final focused = FocusManager.instance.primaryFocus?.context;
    var inside = element == focused;
    focused?.visitAncestorElements((ancestor) {
      if (ancestor == element) inside = true;
      return !inside;
    });
    return inside;
  }

  Future<void> tab(WidgetTester t, {bool reverse = false}) async {
    if (reverse) await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.tab);
    if (reverse) await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await t.pumpAndSettle();
  }

  Widget layered(Widget page) => host(Stack(fit: StackFit.expand, children: [
    page,
    Positioned(top: 0, left: 0, right: 0, child: WorkspaceWindowChromeStrip(
      onMinimizeWindow: () => fail('minimized'),
      onToggleMaximize: () => fail('maximized'),
      onCloseWindow: () => fail('window closed'),
    )),
  ]));

  Future<void> openGuide(WidgetTester t, SqliteLibraryRepository repo, {int count = 3}) async {
    await t.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.runAsync(() => repo.addStreamFavorite(
      workId: 'bangumi:1', label: 'Alpha',
      payload: {'bangumiId': 1, 'name': 'Alpha'}, now: DateTime.utc(2026),
    ));
    final client = MockClient((request) async {
      if (request.url.path == '/v0/episodes') {
        return reply({'total': count, 'data': [
          for (int i = 1; i <= count; i++)
            {'id': 100 + i, 'type': 0, 'sort': i, 'name': 'Chapter $i'},
        ]});
      }
      return reply({'total': 0, 'data': <Object>[]});
    });
    final controller = StreamWorkspaceController();
    await t.pumpWidget(layered(Focus(autofocus: true, child: StreamWorkspace(
      embedded: true,
      controller: controller,
      repositoryResolver: () async => repo,
      storeFactory: () => BangumiDiscoveryStore(
        client: HttpBangumiSearchClient(client: client),
      ),
    ))));
    controller.openSubject(root);
    await pumpGuideUntil(t, () => find.byType(WorkDetailView).evaluate().isNotEmpty &&
        !t.widget<WorkDetailView>(find.byType(WorkDetailView)).model.isLoading);
    await t.tap(by('work-detail-hero-overflow'));
    await t.pumpAndSettle();
    await t.tap(by('work-detail-series-guide'));
    await pumpGuideUntil(t, () => find.text('已收藏作品').evaluate().isNotEmpty &&
        key('work-toggle-bangumi:1').evaluate().isNotEmpty);
    expect(by('workspace-window-close'), findsOneWidget);
    expect(by('stream-workspace-back-work'), findsOneWidget);
  }

  final guide = find.byType(SeriesGuideProductionView);
  for (final (count, reverse, withSource) in [
    for (final n in [3, 12])
      for (final direction in [false, true])
        for (final enabled in [false, true]) (n, direction, enabled),
  ]) {
    testGuideWithDatabase('real guide cycles visible focus (episodes=$count reverse=$reverse source=$withSource)', (t, repo) async {
      if (withSource) await seedGuideSource(t, repo);
      await openGuide(t, repo, count: count);
      await t.tap(key('work-toggle-bangumi:1'));
      await t.pumpAndSettle();
      final visited = <FocusNode>[];
      // Keep all 17/44 existing stops with a source. Without one, next and
      // each play action are unavailable, while the reordering controls remain.
      final expected = withSource ? 8 + count * 3 : 7 + count * 2;
      expect(t.widget<FilledButton>(key('next-action')).onPressed != null, withSource);
      void expectVisible(FocusNode node, String step) {
        final viewport = Scrollable.of(node.context!).context.findRenderObject()! as RenderBox;
        final visible = viewport.localToGlobal(Offset.zero) & viewport.size;
        expect(node.rect.top, greaterThanOrEqualTo(visible.top - .01), reason: step);
        expect(node.rect.bottom, lessThanOrEqualTo(visible.bottom + .01), reason: step);
      }
      // First/last Tab, a full cycle, then the same cycle in reverse.
      for (var i = 0; i <= expected; i++) {
        await tab(t, reverse: reverse);
        final node = FocusManager.instance.primaryFocus!;
        expect(focusedInside(guide), isTrue, reason: 'step $i left the guide: $node');
        if (i == 0) {
          expect(focusedInside(key(reverse ? 'move-segment-down-bangumi:1:ep:${100 + count}'
              : 'binding-pick-file')), isTrue);
        }
        expectVisible(node, 'step $i');
        if (visited.contains(node)) {
          expect(node, same(visited.first));
          break;
        }
        visited.add(node);
      }
      expect(visited, hasLength(expected));
      for (final node in visited.reversed) {
        await tab(t, reverse: !reverse);
        expect(FocusManager.instance.primaryFocus, same(node));
        expectVisible(node, 'return cycle');
      }
    });
  }

  testGuideWithDatabase('six Tabs then two pointer returns never leave focus on window close', (t, repo) async {
    await openGuide(t, repo);
    final escaped = <String>[];
    for (int i = 1; i <= 6; i++) {
      await tab(t);
      if (!focusedInside(guide)) {
        final hit = ['workspace-window-minimize', 'workspace-window-maximize',
          'workspace-window-close', 'stream-workspace-back-work']
          .where((s) => focusedInside(by(s))).firstOrNull;
        escaped.add('$i=$hit');
      }
    }
    await t.tap(key('work-toggle-bangumi:1'));
    await t.pumpAndSettle();
    await t.tap(key('open-work-bangumi:1'));
    await t.pumpAndSettle();
    expect(guide, findsNothing);
    final overDetail = focusedInside(by('workspace-window-chrome-strip'));
    await t.tap(by('stream-workspace-back-work'));
    await t.pumpAndSettle();
    expect(find.byType(WorkDetailView), findsNothing);
    expect((escaped.join(','), overDetail, focusedInside(by('workspace-window-chrome-strip'))),
        ('', false, false));
  });

  testGuideWithDatabase('loading owns traversal, error stays inside and a valid opener is restored', (t, repo) async {
    final gate = Completer<void>();
    unawaited(repo.readSnapshot((_) => gate.future));
    final opener = FocusNode();
    addTearDown(opener.dispose);
    var open = false;
    late bool loadingOwnsTab;
    try {
      await t.pumpWidget(layered(StatefulBuilder(builder: (_, update) => Stack(children: [
        TextButton(autofocus: true, focusNode: opener,
          onPressed: () => update(() => open = true), child: const Text('Open')),
        if (open) Positioned.fill(child: SeriesGuideProductionView(
          repository: repo, scope: scope, onClose: () => update(() => open = false),
        )),
      ]))));
      await t.pumpAndSettle();
      expect(opener.hasPrimaryFocus, isTrue);
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pumpAndSettle();
      expect(key('production-loading'), findsOneWidget);
      await tab(t);
      loadingOwnsTab = focusedInside(guide);
      unawaited(repo.close());
    } finally {
      gate.complete();
    }
    await pumpGuideUntil(t, () => find.text('读取本机系列指南数据失败').evaluate().isNotEmpty);
    expect(find.text('读取本机系列指南数据失败'), findsOneWidget);
    await tab(t, reverse: true);
    expect(focusedInside(key('binding-close')), isTrue);
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pumpAndSettle();
    expect(guide, findsNothing);
    expect(opener.hasPrimaryFocus, isTrue);
    expect(loadingOwnsTab, isTrue);
  });

  testGuideWithDatabase('a covered guide yields focus through late completion and removal', (t, repo) async {
    final gate = Completer<void>();
    unawaited(repo.readSnapshot((_) => gate.future));
    final upper = FocusNode();
    addTearDown(upper.dispose);
    final open = ValueNotifier(true);
    addTearDown(open.dispose);
    try {
      await t.pumpWidget(layered(ValueListenableBuilder(
        valueListenable: open,
        builder: (_, visible, _) => visible
            ? SeriesGuideProductionView(repository: repo, scope: scope, onClose: () {})
            : const SizedBox(),
      )));
      await t.pumpAndSettle();
      expect(key('production-loading'), findsOneWidget);
      unawaited(showDialog<void>(
        context: t.element(guide),
        builder: (context) => AlertDialog(actions: [
          TextButton(autofocus: true, focusNode: upper, onPressed: () => Navigator.pop(context),
            child: const Text('Done')),
        ]),
      ));
      await t.pumpAndSettle();
      expect(upper.hasPrimaryFocus, isTrue);
    } finally {
      gate.complete();
    }
    await pumpGuideUntil(t, () => key('binding-close').evaluate().isNotEmpty);
    expect(upper.hasPrimaryFocus, isTrue);
    open.value = false;
    await t.pumpAndSettle();
    expect(guide, findsNothing);
    expect(upper.hasPrimaryFocus, isTrue);
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
  });

  Future<void> tabToRing(WidgetTester tester, Finder target) async {
    final ring = find.ancestor(
      of: target,
      matching: find.byWidgetPredicate(
        (w) =>
            w is DecoratedBox &&
            w.position == DecorationPosition.foreground &&
            w.decoration is BoxDecoration &&
            (w.decoration as BoxDecoration).border?.top.color ==
                tokens.focusRingColor,
      ),
    );
    for (var i = 0; i < 16 && ring.evaluate().isEmpty; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
    }
    expect(ring, findsOneWidget);
  }

  testWidgets(
    'fallback work opens once with Space, disabled rows stay inactive',
    (tester) async {
      final opened = <String>[];
      Widget page(bool allow) => host(
        SeriesGuideView(
          scope: SeriesGuideScope(SeriesGuideScopeKind.series, 's'),
          fallbackWorks: [work],
          onOpenWork: allow ? opened.add : null,
        ),
      );
      await tester.pumpWidget(page(true));
      await tester.pumpAndSettle();
      final row = key('fallback-work-w');
      await tabToRing(tester, row);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.space);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      expect(opened, ['w']);
      await tester.tap(row);
      expect(opened, ['w', 'w']);
      await tester.pumpWidget(page(false));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.tap(row);
      expect(opened, ['w', 'w']);
    },
  );

  testWidgets(
    'Enter plays the selected segment once and reordering stays independent',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1000, 1250));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final played = <String>[];
      final moved = <String>[];
      await tester.pumpWidget(
        host(
          SeriesGuideView(
            scope: scope,
            document: document,
            library: SeriesGuideLibraryState(ownedSegmentIds: ['a']),
            onPlayCandidate: (c) => played.add(c.segmentId),
            onMoveSegment: (w, id, delta) => moved.add(id),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(key('work-toggle-w'));
      await tester.pumpAndSettle();
      final row = key('segment-a');
      expect(row, findsOneWidget);
      await tabToRing(tester, row);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(played, ['a']);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(moved, ['a']);
      expect(played, ['a']);
      await tester.tap(row);
      await tester.pumpAndSettle();
      expect(played, ['a', 'a']);
      expect(tester.takeException(), isNull);
    },
  );
}
