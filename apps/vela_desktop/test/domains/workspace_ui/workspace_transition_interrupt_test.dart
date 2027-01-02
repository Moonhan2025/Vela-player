import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/index.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/motion/vela_matched_poster_flight.dart';
import 'package:vela_desktop/src/ui/shell/shell_command_palette_helper.dart';
import 'package:vela_desktop/src/ui/shell/workspace_shell/workspace_history_and_labels.dart';
import 'package:vela_desktop/src/ui/workspace/history/workspace_history_page.dart';
import 'package:vela_desktop/src/ui/workspace/search/workspace_search_page.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_models.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_transition.dart';

class _Player extends Fake implements VelaPlayerController {
  @override
  bool get mediaVisible => false;
}

Widget _stage(Widget child, {bool light = false, bool reduced = false}) =>
    MaterialApp(home: Scaffold(body: VelaAppearanceScope(
      tokens: VelaVisualTokens.fromPreferences(AppearancePreferences(
        surfaceTheme: light ? VelaSurfaceTheme.chromaticLight : VelaSurfaceTheme.chromaticDark,
        reduceMotion: reduced,
      )),
      child: child,
    )));

double _fade(WidgetTester t) => t.widget<FadeTransition>(
  find.descendant(of: find.byType(WorkspaceEntrance), matching: find.byType(FadeTransition)).first,
).opacity.value;

const _step = Duration(milliseconds: 35);

void main() {
  testWidgets('search, history and immediate return keep the spring and only the current editor', (t) async {
    final opened = <String>[];
    final actions = ShellSearchActions(
      controller: _Player(),
      openSeries: (id) async { opened.add(id); },
      openSource: (_) async => fail('source'),
      openSettings: (_, _) => fail('settings'),
      openSubject: (_) => fail('subject'),
      openDiscoveryTab: () => fail('discovery'),
      openOnlineSourcesSegment: () => fail('online'),
    );
    addTearDown(actions.dispose);
    final key = GlobalKey<WorkspaceSearchPageState>();
    final delayed = Completer<List<WorkspaceHistoryRow>>();
    WorkspaceSearchLocation? location;
    Object route = WorkspaceTab.home;
    var version = 0, backs = 0;
    late StateSetter update;
    const search = 'search', history = 'history';
    await t.pumpWidget(_stage(StatefulBuilder(builder: (_, setState) {
      update = setState;
      return WorkspaceEntrance(
        identity: route,
        child: switch (route) {
          search => WorkspaceSearchPage(
            key: key, actions: actions, version: version,
            entries: [
              const CommandPaletteEntry(id: 'series:a', title: 'Alpha',
                  kind: CommandPaletteEntryKind.recentWatch),
              if (version > 0)
                const CommandPaletteEntry(id: 'series:b', title: 'Alpha II',
                    kind: CommandPaletteEntryKind.recentWatch),
            ],
            isCurrent: () => route == search, restore: location,
            onClose: () => setState(() {
              key.currentState!.leave();
              route = WorkspaceTab.home;
              backs++;
            }),
          ),
          history => WorkspaceHistoryPage(
            binding: 1, revision: version, load: () => delayed.future,
            lookup: (_) async => null, detailsFor: (_) => null,
            onBack: () => setState(() { route = search; backs++; }),
          ),
          _ => const Text('Home'),
        },
      );
    })));
    expect(_fade(t), 1);
    update(() => route = search);
    await t.pump();
    expect(_fade(t), 0);
    await t.pump(_step);
    final initial = key.currentState!;
    final mid = _fade(t);
    expect(mid, inExclusiveRange(0, 1));
    await t.enterText(find.byType(TextField), 'Alpha');
    update(() => version++);
    await t.pump();
    expect(find.text('Alpha II'), findsOneWidget);
    initial.focusSearch();
    initial.focusSearch();
    await t.pump();
    expect(key.currentState, same(initial));
    expect(_fade(t), closeTo(mid, .001));
    location = initial.leave();
    expect(location?.query, 'Alpha');
    update(() => route = history);
    await t.pump();
    await t.pump();
    expect(find.byType(TextField), findsNothing);
    expect(key.currentState, isNull);
    expect(_fade(t), closeTo(mid, .001));
    await t.pump(_step);
    final returning = _fade(t);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pump();
    await t.pump();
    expect(backs, 1);
    expect(_fade(t), closeTo(returning, .001));
    expect(find.byType(WorkspaceHistoryPage), findsNothing);
    expect(key.currentState, isNot(same(initial)));
    delayed.complete([]);
    await t.pumpAndSettle();
    expect(_fade(t), 1);
    expect(t.widget<TextField>(find.byType(TextField)).controller!.text, 'Alpha');
    expect(t.widget<EditableText>(find.byType(EditableText)).focusNode.hasFocus, isTrue);
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pump();
    expect(opened, ['a']);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(backs, 2);
    expect(find.text('Home'), findsOneWidget);
    expect(key.currentState, isNull);
    await t.pumpWidget(const SizedBox());
    expect(t.binding.transientCallbackCount, 0);
  });

  testWidgets('history refresh, details and return restore the chosen action under a theme change', (t) async {
    var revision = 1, opens = 0;
    final opening = Completer<void>();
    final WorkspaceHistoryRow row = (
      rowKey: 'stable', workId: 'work', season: 1, episodeKey: 'ep',
      episodeNumber: 1, online: false, locator: null, sources: const [],
      revision: 1, sourceRevision: null, title: 'Episode', detail: '1',
      rawQuery: 'Episode', at: DateTime(2020), positionMs: 10, durationMs: 1000,
      completed: false, disabledReason: null, open: () async => fail('play'),
    );
    Future<void> render({bool detail = false, bool reduced = false}) async {
      await t.pumpWidget(_stage(
        WorkspaceEntrance(
          identity: detail ? 'details' : 'history',
          child: detail ? const Text('Details') : WorkspaceHistoryPage(
            binding: 1, revision: revision, load: () async => [row],
            lookup: (_) async => null,
            detailsFor: (_) => () async {
              if (++opens == 1) await opening.future;
            },
            onBack: () => fail('back'),
          ),
        ),
        light: revision > 1, reduced: reduced,
      ));
      await t.pump();
    }

    await render();
    await t.pump(_step);
    final mid = _fade(t);
    expect(mid, inExclusiveRange(0, 1));
    revision++;
    await render();
    expect(_fade(t), closeTo(mid, .001));
    await t.tap(find.text('Episode'));
    await t.tap(find.text('Episode'));
    expect(opens, 1);
    await render(detail: true);
    opening.complete();
    expect(find.byType(WorkspaceHistoryPage), findsNothing);
    await render(reduced: true);
    await t.pumpAndSettle();
    expect(_fade(t), 1);
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pump();
    expect(opens, 2);
    await render();
    expect(_fade(t), 1);
    await t.pumpWidget(const SizedBox());
    await t.pumpAndSettle();
    expect(t.binding.transientCallbackCount, 0);
  });

  for (final mode in ['missing', 'muted', 'outside', 'clip', 'scroll', 'reduce', 'resize', 'dispose', 'replace']) {
    testWidgets('poster source recycling and interruption: $mode', (t) async {
      final flight = VelaPosterFlightController();
      var disposed = false, settled = 0;
      addTearDown(() { if (!disposed) flight.dispose(); });
      final source = GlobalKey();
      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      final overlay = find.byWidgetPredicate((w) => w is RepaintBoundary &&
          w.child is ClipRRect && (w.child as ClipRRect).child is ColoredBox);
      Future<void> scene({bool recycled = false, bool reduced = false, bool light = false}) =>
          t.pumpWidget(_stage(
            VelaPosterFlightScope(controller: flight, child: Stack(children: [
              if (!recycled) Positioned(
                top: 20, left: 20,
                child: TickerMode(enabled: mode != 'muted',
                    child: SizedBox(key: source, width: 40, height: 60)),
              ),
              if (mode != 'missing') Positioned(
                top: 80, left: mode == 'outside' ? 2000 : 220,
                width: 140, height: 160,
                child: SingleChildScrollView(
                  controller: scroll,
                  child: Column(children: [
                    if (mode == 'clip') const SizedBox(height: 240),
                    const VelaPosterFlightTarget(
                      workKey: 'work',
                      child: SizedBox(width: 90, height: 120),
                    ),
                    const SizedBox(height: 500),
                  ]),
                ),
              ),
            ])),
            light: light, reduced: reduced,
          ));

      await scene();
      int capture() => flight.captureSource(workKey: 'work', sourceContext: source.currentContext!);
      final first = capture();
      flight.whenSettled(() => settled++);
      if (mode == 'muted') {
        expect(first, 0);
      } else {
        expect(first, greaterThan(0));
        if (mode == 'replace') expect(capture(), greaterThan(first));
        await scene(recycled: true);
        expect(source.currentContext, isNull);
        await t.pump();
        if (mode == 'missing') {
          expect(overlay, findsOneWidget);
          await t.pump(const Duration(milliseconds: 420));
        } else if (mode != 'outside' && mode != 'clip') {
          expect(flight.isFlying, isTrue);
          expect(overlay, findsOneWidget);
          await t.pump(_step);
          await scene(recycled: true, light: true);
          expect(overlay, findsOneWidget);
          expect(settled, 0);
          switch (mode) {
            case 'scroll':
              scroll.jumpTo(320);
              await t.pump(_step);
            case 'reduce':
              await scene(recycled: true, reduced: true);
            case 'resize':
              addTearDown(() => t.binding.setSurfaceSize(null));
              await t.binding.setSurfaceSize(const Size(900, 700));
              await t.pump();
            case 'dispose':
              flight.dispose();
              disposed = true;
            case 'replace':
              await t.pump(const Duration(milliseconds: 300));
          }
        }
      }
      await t.pump();
      expect(flight.isTransitioning, isFalse);
      expect(flight.hasActiveOverlay, isFalse);
      expect(flight.hiddenTargetWorkKey, isNull);
      expect(overlay, findsNothing);
      if (mode != 'missing') {
        final target = find.byType(VelaPosterFlightTarget);
        expect(t.widget<Opacity>(find.descendant(of: target, matching: find.byType(Opacity))).opacity, 1);
      }
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 1));
      expect(settled, disposed ? 0 : 1);
      expect(t.binding.transientCallbackCount, 0);
    });
  }
}
