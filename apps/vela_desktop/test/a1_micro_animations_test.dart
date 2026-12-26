import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/physics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/ui/home_landing_slot.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/view.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/motion/vela_spring_motion.dart';
import 'package:vela_desktop/src/ui/playback_loading_overlay.dart';
import 'package:vela_desktop/src/ui/vela_poster_card.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery/cards.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery/models.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail/hero_widgets.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_models.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_sidebar.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_transition.dart';

Duration ms(int n) => Duration(milliseconds: n);

Future<void> quiet(WidgetTester tester) async {
  // Flutter completes the interpolation on the first tick strictly past its duration.
  await tester.pump(ms(1));
  expect(tester.binding.transientCallbackCount, 0);
  expect(
    await tester.pumpAndSettle(
      ms(20),
      EnginePhase.sendSemanticsUpdate,
      ms(600),
    ),
    1,
  );
  await tester.pump(const Duration(seconds: 5));
  expect(tester.binding.transientCallbackCount, 0);
  expect(tester.binding.hasScheduledFrame, isFalse);
}

void main() {
  testWidgets(
    'retained detail stops immediately on playback and re-enters once',
    (t) async {
      Widget stage({bool playing = false, bool reduced = false}) => MaterialApp(
        home: VelaAppearanceScope(
          tokens: VelaVisualTokens.fromPreferences(
            AppearancePreferences(reduceMotion: reduced),
          ),
          child: Offstage(
            offstage: playing,
            child: TickerMode(
              enabled: !playing,
              child: const WorkspaceEntrance(
                identity: 'work',
                child: RatingHistogram(
                  workId: 'work',
                  counts: {1: 1, 10: 5},
                  barColor: Colors.blue,
                ),
              ),
            ),
          ),
        ),
      );
      double opacity() => t
          .widget<FadeTransition>(
            find.descendant(
              of: find.byType(WorkspaceEntrance),
              matching: find.byType(FadeTransition),
            ),
          )
          .opacity.value;
      await t.pumpWidget(stage());
      await t.pump(ms(50));
      expect(opacity(), inExclusiveRange(0, 1));
      expect(t.binding.transientCallbackCount, 2);
      await t.pumpWidget(stage(playing: true));
      expect(t.binding.transientCallbackCount, 0);
      await quiet(t);
      await t.pumpWidget(stage());
      expect(opacity(), 0);
      await t.pump(ms(45));
      await t.pumpWidget(stage(reduced: true));
      expect(opacity(), 1);
      expect(t.binding.transientCallbackCount, 0);
      await quiet(t);
    },
  );

  for (final mode in ['normal', 'app', 'system']) {
    final reduced = mode != 'normal';
    final tokens = VelaVisualTokens.fromPreferences(
      AppearancePreferences(reduceMotion: mode == 'app'),
    );
    Widget host(Widget child, {bool playing = false}) => MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(disableAnimations: mode == 'system'),
        child: VelaAppearanceScope(
          tokens: tokens,
          child: Material(
            child: Offstage(
              offstage: playing,
              child: TickerMode(enabled: !playing, child: child),
            ),
          ),
        ),
      ),
    );
    testWidgets('$mode segment pill tracks unequal button bounds', (t) async {
      Widget strip(WorkspaceSourcesSegment segment) => host(
        Center(
          child: SourcesSegmentStrip(segment: segment, onSelectSegment: (_) {}),
        ),
      );
      final target = find.byType(SourcesSegmentStrip);
      Rect bounds(String name) => t
          .getRect(find.byKey(ValueKey('workspace-sources-segment-$name')))
          .shift(-t.getTopLeft(target));
      void check(double progress) {
        final rect = Rect.lerp(bounds('online'), bounds('local'), progress)!;
        expect(
          target,
          paints..rrect(
            rrect: VelaVisualTokensFlutterX.badgeRadius.toRRect(rect),
            color: tokens.accentColor,
          ),
        );
      }

      await t.pumpWidget(strip(WorkspaceSourcesSegment.online));
      check(0);
      await t.pumpWidget(strip(WorkspaceSourcesSegment.local));
      check(reduced ? 1 : 0);
      if (reduced) expect(t.binding.transientCallbackCount, 0);
      await t.pump(ms(90));
      const rate = 400 / 180;
      const spec = VelaMotionTokens.snappy;
      final spring = SpringSimulation(
        SpringDescription(
          mass: spec.mass,
          stiffness: spec.stiffness * rate * rate,
          damping: spec.damping * rate,
        ),
        -1, 1, 0,
      );
      check(reduced ? 1 : (spring.x(.09) + 1) / 2);
      await t.pump(ms(90));
      check(1);
      await quiet(t);
    });
    testWidgets('$mode floating phase fades both ways and stays idle', (
      t,
    ) async {
      final phase = StreamPlayPhaseState(
        workId: 'a',
        chapterKey: 'c',
        phase: StreamPlayPhase.sniffingStream,
        startedAt: DateTime.now(),
      );
      Widget detail(bool active) => host(
        WorkDetailView(
          model: WorkDetailViewModel(workId: 'a', title: 'A'),
          playPhase: active ? phase : null,
          onCancelPlayPhase: () {},
        ),
      );
      final fade = find.byKey(const ValueKey('work-detail-phase-opacity'));
      double alpha() => t.widget<Opacity>(fade).opacity;
      await t.pumpWidget(detail(false));
      await t.pumpAndSettle();
      await t.pumpWidget(detail(true));
      expect(alpha(), reduced ? 1 : 0);
      if (reduced) expect(t.binding.transientCallbackCount, 0);
      await t.pump(ms(80));
      expect(alpha(), reduced ? equals(1) : inExclusiveRange(0, 1));
      await t.pump(ms(80));
      expect(alpha(), 1);
      await quiet(t);
      await t.pumpWidget(detail(false));
      if (reduced) {
        expect(fade, findsNothing);
        expect(t.binding.transientCallbackCount, 0);
      } else {
        expect(alpha(), 1);
        expect(
          find
              .byKey(const ValueKey('work-detail-floating-cancel-phase'))
              .hitTestable(),
          findsNothing,
        );
      }
      await t.pump(ms(80));
      if (!reduced) expect(alpha(), inExclusiveRange(0, 1));
      await t.pump(ms(80));
      expect(fade, findsNothing);
      await quiet(t);
    });
    testWidgets('$mode source strip follows selection in 180 ms', (t) async {
      Widget strip(int index) => host(
        Center(
          child: SourceTabStrip(
            index: index,
            children: const [
              SizedBox(width: 80, height: 40),
              SizedBox(width: 92, height: 40),
            ],
          ),
        ),
      );
      await t.pumpWidget(strip(0));
      await t.pumpWidget(strip(1));
      if (reduced) expect(t.binding.transientCallbackCount, 0);
      await t.pump(ms(90));
      expect(t.binding.transientCallbackCount, reduced ? 0 : 1);
      await t.pump(ms(90));
      await quiet(t);
    });
    testWidgets('$mode chapter still lifts on hover', (t) async {
      await t.pumpWidget(
        host(
          WorkDetailView(
            model: WorkDetailViewModel(
              workId: 'a',
              title: 'A',
              seasons: [
                WorkSeasonViewData(
                  seasonKey: 's',
                  label: 's',
                  chapters: [
                    WorkChapterViewData(
                      chapterKey: 'c',
                      title: 'c',
                      thumbnailFile: File('missing.jpg'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
      final target = find.byKey(const ValueKey('work-detail-chapter-c'));
      await t.scrollUntilVisible(target, 180,
        scrollable: find.descendant(
          of: find.byKey(const ValueKey('work-detail-scroll')),
          matching: find.byType(Scrollable),
        ).first,
      );
      await t.pumpAndSettle();
      final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      final frame = find
          .descendant(of: target, matching: find.byType(AnimatedContainer))
          .first;
      await mouse.moveTo(t.getCenter(target));
      await t.pump();
      final container = t.widget<AnimatedContainer>(frame);
      expect(container.duration, reduced ? Duration.zero : ms(140));
      expect(container.transform!.storage[13], reduced ? 0 : -2);
      await t.pump(ms(141));
      await quiet(t);
    });
    testWidgets('$mode page, rail and interrupted playback', (t) async {
      Widget page(WorkspaceTab tab, {bool playing = false}) => host(
        Row(
          children: [
            WorkspaceSidebar(activeTab: tab, onTabSelected: (_) {}),
            Expanded(
              child: WorkspaceTransition(
                identity: tab,
                index: tab.index,
                child: Text(tab.name),
              ),
            ),
          ],
        ),
        playing: playing,
      );
      double y() => t
          .getTopLeft(
            find.descendant(
              of: find.byType(WorkspacePill),
              matching: find.byType(DecoratedBox),
            ),
          )
          .dy;
      double scale() => t
          .widget<Transform>(
            find.descendant(
              of: find.byType(WorkspaceEntrance),
              matching: find.byType(Transform),
            ),
          )
          .transform
          .storage[0];
      double opacity() => t
          .widget<FadeTransition>(
            find.descendant(
              of: find.byType(WorkspaceEntrance),
              matching: find.byType(FadeTransition),
            ),
          )
          .opacity.value;
      await t.pumpWidget(page(WorkspaceTab.home));
      await quiet(t);
      final start = y();
      await t.pumpWidget(page(WorkspaceTab.sources));
      expect(scale(), reduced ? 1 : .985);
      expect(opacity(), reduced ? 1 : 0);
      if (reduced) expect(t.binding.transientCallbackCount, 0);
      await t.pump(ms(90));
      final middle = y();
      expect(middle, greaterThan(start));
      // A 480 ms smooth spring is time-scaled into the 220 ms page budget.
      final spring = SpringSimulation(
        const SpringDescription(mass: 1, stiffness: 280, damping: 33.5),
        0, 1, 0,
      );
      expect(
        opacity(),
        closeTo(reduced ? 1 : spring.x(.480 * 90 / 220), .001),
      );
      await t.pump(ms(90));
      expect(y(), reduced ? equals(middle) : greaterThan(middle));
      await t.pump(ms(40));
      expect(scale(), 1);
      await quiet(t);
      await t.pumpWidget(page(WorkspaceTab.library));
      await t.pump(ms(30));
      await t.pumpWidget(page(WorkspaceTab.library, playing: true));
      await quiet(t);
    });
    testWidgets('$mode histogram staggers and resets on work change', (
      t,
    ) async {
      Widget chart(String id) => host(
        RatingHistogram(
          workId: id,
          counts: const {1: 2, 10: 3},
          barColor: tokens.accentColor,
        ),
      );
      RatingDistributionPainter painter() =>
          t
                  .widget<CustomPaint>(
                    find.byKey(const ValueKey('work-detail-rating-histogram')),
                  )
                  .painter!
              as RatingDistributionPainter;
      await t.pumpWidget(chart('a'));
      expect(painter().progress, reduced ? 1 : 0);
      if (reduced) await quiet(t);
      await t.pump(ms(90));
      expect(painter().growth(0), greaterThan(0));
      expect(painter().growth(9), reduced ? 1 : 0);
      await t.pump(ms(270));
      expect(painter().growth(9), 1);
      await t.pumpWidget(chart('a'));
      await quiet(t);
      await t.pumpWidget(chart('b'));
      expect(painter().progress, reduced ? 1 : 0);
      await t.pump(ms(360));
      await quiet(t);
    });
    testWidgets('$mode loading fades both ways, then playback stays idle', (
      t,
    ) async {
      final state = ValueNotifier(const MediaOpeningState());
      addTearDown(state.dispose);
      await t.pumpWidget(
        host(PlaybackLoadingOverlay(openingMediaNotifier: state)),
      );
      await quiet(t);
      final fade = find.byKey(const ValueKey('playback-loading-opacity'));
      double alpha() => t.widget<Opacity>(fade).opacity;
      state.value = const MediaOpeningState(isOpening: true);
      await t.pump();
      expect(alpha(), reduced ? 1 : 0);
      await t.pump(ms(80));
      expect(alpha(), reduced ? equals(1) : inExclusiveRange(0, 1));
      await t.pump(ms(80));
      expect(alpha(), 1);
      await quiet(t);
      state.value = const MediaOpeningState();
      await t.pump();
      await t.pump(ms(80));
      if (!reduced) expect(alpha(), inExclusiveRange(0, 1));
      await t.pump(ms(81));
      expect(fade, findsNothing);
      await quiet(t);
    });
    for (final discovery in [false, true]) {
      testWidgets('$mode hover lift discovery=$discovery', (t) async {
        final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: Offset.zero);
        addTearDown(mouse.removePointer);
        final card = discovery
            ? SubjectCard(
                section: StreamDiscoverySection.popular,
                subject: const BangumiSubjectCandidate(
                  id: 1,
                  name: 'a',
                  nameCn: 'a',
                ),
                tokens: tokens,
                isFavorite: false,
                onOpen: () {},
                onToggleFavorite: null,
              )
            : VelaPosterCard(title: 'a', onTap: () {});
        await t.pumpWidget(
          host(Center(child: SizedBox(width: 160, child: card))),
        );
        await t.pumpAndSettle();
        final frame = find
            .descendant(
              of: find.byWidget(card),
              matching: find.byType(VelaTactilePress),
            )
            .first;
        final clip = find
            .descendant(of: frame, matching: find.byType(ClipRRect))
            .first;
        double y() => t.getTopLeft(clip).dy;
        final start = y();
        await mouse.moveTo(t.getCenter(clip));
        await t.pump();
        final policy = VelaMotionPolicy.of(t.element(frame));
        expect(policy.hoverDuration, reduced ? Duration.zero : ms(140));
        final rim = t.widget<Container>(
          find.descendant(
            of: frame,
            matching: find.byWidgetPredicate(
              (w) => w is Container && w.foregroundDecoration is BoxDecoration,
            ),
          ).first,
        );
        final decoration = rim.foregroundDecoration! as BoxDecoration;
        expect(decoration.border!.top.width, 1);
        expect(decoration.border!.top.color, tokens.cardInnerBorderColor);
        if (reduced) expect(t.binding.transientCallbackCount, 0);
        await t.pump(ms(70));
        expect(start - y(), reduced ? equals(0) : inExclusiveRange(0, 2));
        await t.pump(ms(70));
        expect(start - y(), reduced ? 0 : 2);
        await quiet(t);
        await mouse.moveTo(Offset.zero);
        await t.pump();
        await t.pump(ms(140));
        expect(y(), start);
        await quiet(t);
      });
    }
  }
}
