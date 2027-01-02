import 'dart:io';
import 'dart:ui' show SemanticsAction, Tristate;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show SemanticsNode;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/workspace.dart';

void main() {
  SemanticsNode onlyFocused(WidgetTester t) {
    final nodes = <SemanticsNode>[];
    void visit(SemanticsNode node) {
      if (node.flagsCollection.isFocused == Tristate.isTrue) nodes.add(node);
      node.visitChildren((child) { visit(child); return true; });
    }
    visit(t.renderObject(find.byType(Scaffold)).owner!.semanticsOwner!.rootSemanticsNode!);
    expect(nodes, hasLength(1));
    return nodes.single;
  }

  for (final theme in VelaSurfaceTheme.values) {
    testWidgets('drawer owns Tab both ways and returns to its opener for $theme', (t) async {
      final scope = find.bySemanticsLabel('剧集抽屉');
      void checkScope() {
        final node = onlyFocused(t);
        expect(node.label, '剧集抽屉');
        expect(t.getSemantics(scope).id, node.id);
        expect(node.flagsCollection.isFocused, Tristate.isTrue);
        expect(node.flagsCollection.isButton, isFalse);
        expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isFalse);
      }
      final trigger = FocusNode();
      addTearDown(trigger.dispose);
      var background = 0, plays = 0, closes = 0;
      final model = WorkspaceDrawerModel(
        seriesCanonicalId: 'work', title: 'Season 2', subtitle: 'Episode 10',
        primaryActionLabel: 'Play', primaryAction: const SeriesPlaybackAction.online(
          state: SeriesPlaybackState.watching,
        ),
        episodes: [WorkspaceDrawerEpisodeModel(
          episodeKey: 's02e10', title: 'Episode 10', seasonNumber: 2, episodeNumber: 10,
        )],
      );
      var open = false, loaded = true, covered = false;
      late StateSetter change;
      await t.pumpWidget(MaterialApp(home: VelaAppearanceScope(
        tokens: VelaVisualTokens.fromPreferences(AppearancePreferences(surfaceTheme: theme)),
        child: StatefulBuilder(builder: (context, setState) {
          change = setState;
          return Scaffold(body: Stack(fit: StackFit.expand, children: [
            Column(children: [
              TextButton(focusNode: trigger, autofocus: true,
                onPressed: () => setState(() => open = true), child: const Text('Open')),
              for (var i = 0; i < 7; i++)
                TextButton(onPressed: () => background++, child: Text('Under $i')),
            ]),
            WorkspaceSeriesDrawer(isOpen: open, model: loaded ? model : null,
              closeOnEscape: !covered, onClose: () => setState(() { closes++; open = false; }),
              onPrimaryPlay: (_) => plays++, onPlayEpisode: (_) => plays++),
          ]));
        }),
      )));
      await t.pumpAndSettle();
      final panel = find.byKey(const ValueKey<String>('workspace-series-drawer-panel'));
      bool inside() {
        final focus = FocusManager.instance.primaryFocus;
        return focus != null && [focus, ...focus.ancestors]
            .any((node) => node.debugLabel == 'workspace-series-drawer-focus');
      }
      expect(trigger.hasPrimaryFocus, isTrue);
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pumpAndSettle();
      expect(panel, findsOneWidget);
      expect(inside(), isTrue, reason: 'opener must release keyboard to drawer');
      checkScope();
      final seen = <FocusNode>{};
      for (final backwards in [false, true]) {
        if (backwards) await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        for (var i = 0; i < 24; i++) {
          await t.sendKeyEvent(LogicalKeyboardKey.tab);
          await t.pumpAndSettle();
          expect(inside(), isTrue, reason: 'Tab $i reversed=$backwards');
          if (!backwards && i == 0) {
            final close = t.getSemantics(find.bySemanticsLabel('关闭抽屉 (Esc)'));
            expect(onlyFocused(t).id, close.id);
            expect(close.flagsCollection.isFocused, Tristate.isTrue);
            expect(close.flagsCollection.isButton, isTrue);
            expect(close.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
            expect(scope, findsNothing);
          }
          seen.add(FocusManager.instance.primaryFocus!);
        }
        if (backwards) await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      }
      expect(seen.length, greaterThan(2));
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect(trigger.hasPrimaryFocus, isTrue);
      expect(panel, findsNothing);
      expect(scope, findsNothing);
      change(() { open = true; loaded = false; });
      await t.pumpAndSettle();
      expect(trigger.hasPrimaryFocus, isTrue);
      change(() { loaded = true; covered = true; });
      await t.pumpAndSettle();
      expect(inside(), isFalse);
      expect(scope, findsNothing);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pump();
      expect(closes, 1);
      change(() => covered = false);
      await t.pumpAndSettle();
      expect(inside(), isTrue);
      checkScope();
      await t.tap(find.byKey(const ValueKey<String>('workspace-drawer-close')));
      await t.pumpAndSettle();
      expect(trigger.hasPrimaryFocus, isTrue);
      expect((closes, background, plays), (2, 0, 0));
    });
  }

  testWidgets('an explicitly empty library episode cannot activate or borrow another season', (t) async {
    final model = WorkspaceDrawerModel(
      seriesCanonicalId: 'same', title: 'Series', subtitle: 'Two seasons',
      primaryActionLabel: '暂不可播', primaryAction: const SeriesPlaybackAction.online(
        state: SeriesPlaybackState.unavailable,
      ),
      episodes: [
        WorkspaceDrawerEpisodeModel(episodeKey: 's1', title: 'First', seasonNumber: 1,
          episodeNumber: 1, sources: const []),
        WorkspaceDrawerEpisodeModel(episodeKey: 's2', title: 'Second', seasonNumber: 2,
          episodeNumber: 1, sources: const [WorkspaceDrawerSourceOption(
            sourceKey: (endpointId: 'disk', providerItemId: 'second'), endpointName: 'Fixture',
            protocol: MediaSourceProtocol.localDirectory, availability: SourceItemAvailability.available,
            summaryLabel: 'Local',
          )]),
      ],
    );
    final played = <String>[];
    await t.pumpWidget(MaterialApp(home: Scaffold(body: Stack(fit: StackFit.expand, children: [
      WorkspaceSeriesDrawer(isOpen: true, model: model, onClose: () {},
        onPlayFromFirst: (_) => played.add('first'), onPrimaryPlay: (_) => played.add('primary'),
        onPlayEpisode: (ep) => played.add(ep.episodeKey)),
    ]))));
    await t.pumpAndSettle();
    final row = find.byKey(const ValueKey('workspace-drawer-episode-s1'));
    await t.ensureVisible(row);
    await t.tap(row);
    await t.pump();
    expect(played, isEmpty);
    expect(find.descendant(of: row, matching: find.text('暂无可用片源')), findsOneWidget);
    expect(t.widget<TextButton>(find.widgetWithText(TextButton, '从第 1 集播放 ›')).onPressed, isNull);
  });
  testWidgets('six Tabs and Enter cannot navigate the shelf through the drawer', (t) async {
    var open = false, switches = 0;
    late StateSetter update;
    final drawer = WorkspaceDrawerModel(
      seriesCanonicalId: 'watch', title: 'Season 2', subtitle: 'Episode 10',
      primaryActionLabel: 'Play', primaryAction: const SeriesPlaybackAction.online(
        state: SeriesPlaybackState.watching,
      ),
      episodes: [WorkspaceDrawerEpisodeModel(episodeKey: 'e10', title: 'Episode 10', episodeNumber: 10)],
    );
    await t.pumpWidget(MaterialApp(home: StatefulBuilder(builder: (context, setState) {
      update = setState;
      return Scaffold(body: Stack(fit: StackFit.expand, children: [
        Column(children: [
          for (var i = 0; i < 8; i++)
            TextButton(autofocus: i == 0, onPressed: () => switches++, child: Text('Page $i')),
        ]),
        WorkspaceSeriesDrawer(isOpen: open, model: drawer,
          onClose: () => setState(() => open = false),
          onPrimaryPlay: (_) {}, onPlayEpisode: (_) {}),
      ]));
    })));
    await t.pumpAndSettle();
    update(() => open = true);
    await t.pumpAndSettle();
    for (var i = 0; i < 6; i++) {
      await t.sendKeyEvent(LogicalKeyboardKey.tab);
      await t.pumpAndSettle();
    }
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pumpAndSettle();
    expect(switches, 0, reason: 'Enter must not reach the covered page');
  });

  for (final count in [50, 300, 1000]) {
    testWidgets('drawer builds viewport only for $count episodes', (tester) async {
      tester.view.devicePixelRatio = count == 50 ? 1 : 2;
      tester.view.physicalSize = const Size(800, 600) * tester.view.devicePixelRatio;
      addTearDown(tester.view.reset);
      String? played;
      var closed = false;
      final model = WorkspaceDrawerModel(
        seriesCanonicalId: 'series',
        title: 'Series',
        subtitle: 'Season 1',
        primaryActionLabel: 'Play',
        primaryAction: const SeriesPlaybackAction.online(state: SeriesPlaybackState.watching),
        posterFile: File('missing-poster-$count.png'),
        episodes: [
          for (var i = 1; i <= count; i++)
            WorkspaceDrawerEpisodeModel(
              episodeKey: 'ep-$i',
              title: 'Episode name $i',
              seasonNumber: 1,
              episodeNumber: i,
              isCurrent: i == 2,
            ),
        ],
      );
      await tester.pumpWidget(MaterialApp(home: VelaAppearanceScope(
        tokens: VelaVisualTokens.fromPreferences(AppearancePreferences.defaults),
        child: Scaffold(body: Stack(children: [
          WorkspaceSeriesDrawer(isOpen: true, model: model, onClose: () => closed = true,
            onPrimaryPlay: (_) {}, onPlayEpisode: (episode) => played = episode.episodeKey),
        ])),
      )));
      final rows = find.byWidgetPredicate(
        (widget) => widget.key is ValueKey<String> &&
            (widget.key! as ValueKey<String>).value.startsWith('workspace-drawer-episode-'),
        skipOffstage: false,
      ).evaluate().length;
      debugPrint('drawer count=$count firstFrameRows=$rows');
      expect(rows, inInclusiveRange(2, 24));
      final poster = tester.widget<Image>(find.byType(Image)).image;
      expect(poster, isA<ResizeImage>().having((image) => image.width, 'cache width', count == 50 ? 480 : 640));
      expect(tester.widget<Text>(find.text('Episode name 2')).style!.fontWeight, FontWeight.w700);
      await tester.tap(find.text('Episode name 2'));
      expect(played, 'ep-2');
      final list = find.descendant(of: find.byType(CustomScrollView), matching: find.byType(Scrollable));
      final last = find.byKey(ValueKey('workspace-drawer-episode-ep-$count'));
      await tester.scrollUntilVisible(last, 1200, scrollable: list, maxScrolls: 80);
      await tester.pumpAndSettle();
      await tester.ensureVisible(last);
      await tester.pump();
      await tester.tap(last);
      expect(played, 'ep-$count');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      expect(closed, isTrue);
    });
  }

  for (final theme in VelaSurfaceTheme.values) {
    testWidgets('both ends of drawer traversal remain visible and actionable for $theme', (t) async {
      await t.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final writes = <SeriesPreference>[];
      var closes = 0;
      final model = WorkspaceDrawerModel(
        seriesCanonicalId: 'work', title: 'Season 2', subtitle: 'Episode 10',
        primaryActionLabel: 'Replay', primaryAction: const SeriesPlaybackAction.online(
          state: SeriesPlaybackState.watching,
        ),
        preference: const SeriesPreference(audioLanguage: 'jpn', danmakuOffsetMs: 500),
        episodes: [WorkspaceDrawerEpisodeModel(
          episodeKey: 'e10', title: 'Episode 10', episodeNumber: 10,
        )],
      );
      await t.pumpWidget(MaterialApp(home: VelaAppearanceScope(
        tokens: VelaVisualTokens.fromPreferences(AppearancePreferences(surfaceTheme: theme)),
        child: Scaffold(body: Stack(fit: StackFit.expand, children: [
          WorkspaceSeriesDrawer(
            isOpen: true, model: model, onClose: () => closes++,
            onPrimaryPlay: (_) => fail('unexpected play'),
            onPlayEpisode: (_) => fail('unexpected episode'),
            onPreferenceChanged: writes.add,
          ),
        ])),
      )));
      await t.pumpAndSettle();
      final panel = find.byKey(const ValueKey<String>('workspace-series-drawer-panel'));
      final first = find.byKey(const ValueKey<String>('workspace-drawer-close'));
      final last = find.byKey(const ValueKey<String>('workspace-drawer-offset-global'));
      Future<void> traverse(Finder target, {bool reverse = false}) async {
        if (reverse) await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await t.sendKeyEvent(LogicalKeyboardKey.tab);
        if (reverse) await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await t.pumpAndSettle();
        final focus = FocusManager.instance.primaryFocus!;
        final viewport = t.getRect(panel);
        final rect = t.getRect(target);
        expect(rect.contains(focus.rect.center), isTrue);
        expect(viewport.intersect(rect), rect, reason: 'target must be entirely in panel $viewport');
        expect(target.hitTestable(), findsOneWidget);
      }
      expect(t.getRect(last).top, greaterThan(t.getRect(panel).bottom));
      await traverse(first);
      final close = onlyFocused(t);
      expect(close.flagsCollection.isButton, isTrue);
      expect(close.label, '关闭抽屉 (Esc)');
      expect(close.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      await traverse(last, reverse: true);
      await traverse(first);
      await traverse(last, reverse: true);
      expect(writes, isEmpty);
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pumpAndSettle();
      expect(writes.single.danmakuOffsetMs, isNull);
      expect(writes.single.audioLanguage, 'jpn');
      await traverse(first);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect(closes, 1);
      expect(t.takeException(), isNull);
    });
  }
}
