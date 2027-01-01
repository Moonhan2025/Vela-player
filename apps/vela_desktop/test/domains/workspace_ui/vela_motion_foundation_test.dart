import 'package:flutter/gestures.dart';
import 'package:flutter/scheduler.dart' show timeDilation;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/motion/vela_matched_poster_flight.dart';
import 'package:vela_desktop/src/ui/motion/vela_smooth_wheel_scroll.dart';
import 'package:vela_desktop/src/ui/motion/vela_spring_motion.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_transition.dart';

Widget _host(
  Widget child, {
  bool lite = false,
  bool reduced = false,
  bool system = false,
}) => MediaQuery(
  data: MediaQueryData(disableAnimations: system),
  child: Directionality(
    textDirection: TextDirection.ltr,
    child: VelaAppearanceScope(
      tokens: VelaVisualTokens.fromPreferences(
        AppearancePreferences.defaults.copyWith(
          reduceMotion: reduced,
          qualityTier: lite ? VisualQualityTier.lite : VisualQualityTier.balanced,
        ),
      ),
      child: child,
    ),
  ),
);

const _tile = SizedBox.square(dimension: 100);

double _opacity(WidgetTester tester, Type type) => tester
    .widget<Opacity>(
      find.descendant(of: find.byType(type), matching: find.byType(Opacity)),
    )
    .opacity;

void main() {
  testWidgets('spring interrupts with current velocity and snaps when disabled', (
    tester,
  ) async {
    final controller = AnimationController.unbounded(vsync: tester);
    addTearDown(controller.dispose);
    animateWithVelaSpring(controller, target: 1);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    final speed = controller.velocity;
    expect(speed, greaterThan(0));
    animateWithVelaSpring(controller, target: 0);
    expect(controller.velocity, closeTo(speed, .001));
    await tester.pumpAndSettle();
    expect(controller.value, 0);
    expect(controller.isAnimating, isFalse);
    animateWithVelaSpring(controller, target: 1, motionDisabled: true);
    expect(controller.value, 1);
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('scope, system and lite policies gate expensive effects', (tester) async {
    for (final flag in ['normal', 'lite', 'reduced', 'system']) {
      await tester.pumpWidget(
        _host(
          _tile,
          lite: flag == 'lite',
          reduced: flag == 'reduced',
          system: flag == 'system',
        ),
      );
      final policy = VelaMotionPolicy.of(tester.element(find.byWidget(_tile)));
      expect(policy.reduced, flag == 'reduced' || flag == 'system');
      expect(policy.isLite, flag == 'lite');
      expect([
        policy.allowBouncy,
        policy.allowMatchedFlight,
        policy.allowShimmer,
        policy.allowSmoothWheel,
        policy.allowFirstScreenStagger,
      ], everyElement(flag == 'normal'));
      expect(
        policy.microSpring,
        flag == 'normal' ? VelaMotionTokens.bouncy : VelaMotionTokens.snappy,
      );
      expect(policy.hoverDuration.inMilliseconds, policy.reduced ? 0 : 140);
      expect(policy.themeDuration.inMilliseconds, policy.reduced ? 0 : 280);
      expect(policy.fadeInDuration.inMilliseconds, policy.reduced ? 0 : 160);
    }
  });

  testWidgets('press preserves both click handlers and releases on cancel', (
    tester,
  ) async {
    int taps = 0, menu = 0;
    await tester.pumpWidget(
      _host(
        VelaTactilePress(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => taps++,
            onSecondaryTap: () => menu++,
            child: _tile,
          ),
        ),
      ),
    );
    await tester.tap(find.byType(GestureDetector), buttons: kSecondaryMouseButton);
    expect(menu, 1);
    expect(tester.binding.transientCallbackCount, 0);
    final gesture = await tester.startGesture(const Offset(100, 100));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 90));
    expect(
      tester.widgetList<Transform>(find.byType(Transform)).last.transform.entry(0, 0),
      lessThan(1),
    );
    await gesture.cancel();
    await tester.pumpAndSettle();
    expect(
      tester.widgetList<Transform>(find.byType(Transform)).last.transform.entry(0, 0),
      1,
    );
    await tester.tap(find.byType(GestureDetector));
    await tester.pumpAndSettle();
    expect(taps, 1);
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('switch moves and rests, disabling motion lands immediately', (
    tester,
  ) async {
    Widget thumb(bool value, {bool reduced = false}) =>
        _host(VelaSpringSwitchThumb(value: value), reduced: reduced);
    await tester.pumpWidget(thumb(false));
    await tester.pumpWidget(thumb(true));
    await tester.pump(const Duration(milliseconds: 60));
    final x = tester.getCenter(find.byType(Container)).dx;
    expect(x, inExclusiveRange(8, 792));
    await tester.pumpAndSettle();
    expect(tester.getCenter(find.byType(Container)).dx, 792);
    await tester.pumpWidget(thumb(false, reduced: true));
    expect(tester.getCenter(find.byType(Container)).dx, 8);
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('first screen slots delay once and never replay after recycling', (
    tester,
  ) async {
    final bucket = PageStorageBucket();
    Widget card(int index) => _host(
      PageStorage(
        bucket: bucket,
        child: VelaFirstScreenStagger(index: index, itemKey: 'a$index', child: _tile),
      ),
    );
    await tester.pumpWidget(card(2));
    await tester.pump(const Duration(milliseconds: 39));
    expect(_opacity(tester, VelaFirstScreenStagger), 0);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump(const Duration(milliseconds: 70));
    expect(_opacity(tester, VelaFirstScreenStagger), inExclusiveRange(0, 1));
    await tester.pumpAndSettle();
    await tester.pumpWidget(_tile);
    await tester.pumpWidget(card(2));
    expect(_opacity(tester, VelaFirstScreenStagger), 1);
    await tester.pumpWidget(card(12));
    expect(_opacity(tester, VelaFirstScreenStagger), 1);
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('bar, popover and image reveal terminate and warm image does not flash', (
    tester,
  ) async {
    await tester.pumpWidget(_host(const VelaStaggeredBarReveal(index: 0, child: _tile)));
    expect(tester.widget<Transform>(find.byType(Transform)).transform.entry(1, 1), 0);
    await tester.pump(const Duration(milliseconds: 360));
    expect(tester.widget<Transform>(find.byType(Transform)).transform.entry(1, 1), 1);
    await tester.pumpWidget(_host(const VelaAnchoredSpringPopover(child: _tile)));
    expect(_opacity(tester, VelaAnchoredSpringPopover), 0);
    await tester.pumpAndSettle();
    expect(_opacity(tester, VelaAnchoredSpringPopover), 1);
    await tester.pumpWidget(_host(const VelaImageFadeIn(ready: false, child: _tile)));
    await tester.pumpWidget(_host(const VelaImageFadeIn(child: _tile)));
    await tester.pump(const Duration(milliseconds: 80));
    expect(_opacity(tester, VelaImageFadeIn), inExclusiveRange(0, 1));
    await tester.pump(const Duration(milliseconds: 80));
    expect(_opacity(tester, VelaImageFadeIn), 1);
    await tester.pumpWidget(_tile);
    await tester.pumpWidget(
      _host(const VelaImageFadeIn(wasSynchronouslyLoaded: true, child: _tile)),
    );
    expect(_opacity(tester, VelaImageFadeIn), 1);
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('shimmer stops on playback, reduced, lite, offstage and disposal', (
    tester,
  ) async {
    for (final mode in [
      'playing',
      'lite',
      'reduced',
      'offstage',
      'inactive',
      'disposed',
    ]) {
      Widget skeleton(String state) => _host(
        Offstage(
          offstage: state == 'offstage',
          child: VelaSkeletonShimmer(
            active: state != 'inactive',
            mediaVisible: state == 'playing',
            child: _tile,
          ),
        ),
        lite: state == 'lite',
        reduced: state == 'reduced',
      );
      await tester.pumpWidget(skeleton('active'));
      expect(tester.binding.transientCallbackCount, greaterThan(0));
      await tester.pumpWidget(mode == 'disposed' ? _tile : skeleton(mode));
      expect(tester.binding.transientCallbackCount, 0, reason: mode);
    }
  });

  testWidgets('late target gets a full flight with a static clipped layer', (tester) async {
    final flight = VelaPosterFlightController();
    addTearDown(flight.dispose);
    final source = GlobalKey();
    var ready = false;
    final entry = OverlayEntry(builder: (_) => Stack(children: [
      Positioned(left: 10, top: 20, child: SizedBox(key: source, width: 80, height: 120)),
      if (ready)
        const Positioned.fill(
          child: WorkspaceEntrance(
            identity: 'detail',
            child: Stack(children: [
              Positioned(left: 310, top: 160,
                child: VelaPosterFlightTarget(workKey: 'work', child: _tile)),
            ]),
          ),
        ),
    ]));
    await tester.pumpWidget(_host(VelaPosterFlightScope(
      controller: flight, child: Overlay(initialEntries: [entry]),
    )));
    int capture() => flight.captureSource(workKey: 'work', sourceContext: source.currentContext!);
    final expired = capture();
    await tester.pump(const Duration(milliseconds: 420));
    expect(flight.generationId, greaterThan(expired));
    final current = capture();
    await tester.pump(const Duration(milliseconds: 400));
    ready = true;
    entry.markNeedsBuild();
    await tester.pump();
    await tester.pump();
    final clip = find.byType(ClipRRect);
    final original = tester.widget<ClipRRect>(clip);
    expect(tester.getTopLeft(clip), const Offset(10, 20));
    expect(tester.getBottomRight(clip), const Offset(90, 140));
    await tester.pump(const Duration(milliseconds: 100));
    expect(flight.generationId, current);
    expect(flight.hasActiveOverlay, isTrue);
    expect(tester.widget<ClipRRect>(clip), same(original));
    expect(tester.getSize(clip), const Size.square(100));
    expect(tester.getTopLeft(clip).dx, inExclusiveRange(10, 310));
    final layer = find.byWidgetPredicate((w) => w is RepaintBoundary && w.child == original);
    expect(layer, findsOneWidget);
    expect(find.ancestor(of: layer, matching: find.byType(Transform)), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 120));
    final builder = find.ancestor(of: layer, matching: find.byType(AnimatedBuilder)).first;
    final t = (tester.widget<AnimatedBuilder>(builder).listenable as Animation<double>).value;
    final expected = Offset.lerp(const Offset(10, 20), const Offset(310, 160), t)!;
    expect(tester.getTopLeft(clip).dx, closeTo(expected.dx, .001));
    expect(tester.getTopLeft(clip).dy, closeTo(expected.dy, .001));
    await tester.pumpAndSettle();
    expect(flight.hasActiveOverlay, isFalse);
    expect(flight.hiddenTargetWorkKey, isNull);
    expect(tester.binding.transientCallbackCount, 0);
    timeDilation = 10;
    try {
      capture();
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 649));
      expect(flight.hasActiveOverlay, isTrue);
      await tester.pump(const Duration(milliseconds: 1));
      expect(flight.hasActiveOverlay, isFalse);
      expect(tester.binding.transientCallbackCount, 0);
    } finally {
      timeDilation = 1;
    }
    entry..remove()..dispose();
    await tester.pumpWidget(_tile);
  });

  testWidgets('root overlay lands and restores the target for every interruption', (
    tester,
  ) async {
    final flight = VelaPosterFlightController();
    final source = GlobalKey();
    final entry = OverlayEntry(
      builder: (_) => Stack(
        children: [
          Positioned(
            left: 10,
            top: 20,
            child: SizedBox(key: source, width: 80, height: 120),
          ),
          const Positioned(
            left: 310,
            top: 160,
            child: VelaPosterFlightTarget(workKey: 'work', child: _tile),
          ),
        ],
      ),
    );
    await tester.pumpWidget(
      _host(
        VelaPosterFlightScope(
          controller: flight,
          child: Overlay(initialEntries: [entry]),
        ),
      ),
    );
    int capture() =>
        flight.captureSource(workKey: 'work', sourceContext: source.currentContext!);
    expect(_opacity(tester, VelaPosterFlightTarget), 1);
    for (final end in ['cancel', 'metrics', 'recapture', 'land', 'timeout']) {
      final generation = capture();
      await tester.pump();
      await tester.pump();
      expect(flight.hiddenTargetWorkKey, 'work');
      expect(flight.hasActiveOverlay, isTrue);
      expect(flight.isFlying, isTrue);
      expect(_opacity(tester, VelaPosterFlightTarget), 0);
      final card = find.byType(ClipRRect);
      expect(tester.getTopLeft(card), const Offset(10, 20));
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.getTopLeft(card).dx, inExclusiveRange(10, 310));
      switch (end) {
        case 'cancel':
          flight.cancelActiveFlight();
        case 'metrics':
          flight.didChangeMetrics();
        case 'recapture':
          flight.captureSource(workKey: 'other', sourceContext: source.currentContext!);
          expect(flight.isFlying, isFalse);
          expect(flight.hiddenTargetWorkKey, isNull);
          expect(flight.hasActiveOverlay, isTrue);
          await tester.pump(const Duration(milliseconds: 420));
        case 'land':
          await tester.pump(const Duration(milliseconds: 200));
        case 'timeout':
          await tester.pump(const Duration(milliseconds: 321));
      }
      expect(flight.generationId, greaterThan(generation), reason: end);
      expect(flight.hasActiveOverlay, isFalse);
      expect(flight.hiddenTargetWorkKey, isNull);
      await tester.pump();
      expect(_opacity(tester, VelaPosterFlightTarget), 1);
      expect(card, findsNothing);
      expect(tester.binding.transientCallbackCount, 0);
    }
    capture();
    await tester.pump();
    await tester.pump();
    expect(flight.hasActiveOverlay, isTrue);
    flight.dispose();
    expect(flight.hasActiveOverlay, isFalse);
    expect(flight.hiddenTargetWorkKey, isNull);
    await tester.pump();
    expect(_opacity(tester, VelaPosterFlightTarget), 1);
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('retained skeleton pauses beyond the viewport and resumes on return', (
    tester,
  ) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      _host(
        SingleChildScrollView(
          controller: controller,
          child: const Column(
            children: [
              VelaSkeletonShimmer(active: true, child: _tile),
              SizedBox(height: 1500),
            ],
          ),
        ),
      ),
    );
    expect(tester.binding.transientCallbackCount, greaterThan(0));
    controller.jumpTo(500);
    await tester.pump();
    expect(tester.binding.transientCallbackCount, 0);
    controller.jumpTo(0);
    await tester.pump();
    expect(tester.binding.transientCallbackCount, greaterThan(0));
    await tester.pumpWidget(_tile);
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('const child under Offstage stops and restarts on visibility change', (
    tester,
  ) async {
    for (final hidden in [false, true, false, true]) {
      await tester.pumpWidget(
        _host(
          Offstage(
            offstage: hidden,
            child: const VelaSkeletonShimmer(active: true, child: _tile),
          ),
        ),
      );
      expect(tester.binding.transientCallbackCount, hidden ? 0 : 1);
    }
  });

  testWidgets('separate lists play independently and reordered keys stay visible', (
    tester,
  ) async {
    final bucket = PageStorageBucket();
    Widget list(String name, int index) => _host(
      PageStorage(
        bucket: bucket,
        child: ListView(
          key: ValueKey(name),
          children: [
            VelaFirstScreenStagger(index: index, itemKey: 'shared', child: _tile),
          ],
        ),
      ),
    );
    await tester.pumpWidget(list('a', 0));
    expect(_opacity(tester, VelaFirstScreenStagger), 0);
    await tester.pumpAndSettle();
    await tester.pumpWidget(list('a', 1));
    expect(_opacity(tester, VelaFirstScreenStagger), 1);
    await tester.pumpWidget(list('b', 0));
    expect(_opacity(tester, VelaFirstScreenStagger), 0);
    await tester.pumpAndSettle();
  });

  testWidgets('an outer hidden layer stops a retained visible inner skeleton', (
    tester,
  ) async {
    for (final hidden in [false, true, false, true]) {
      await tester.pumpWidget(
        _host(
          Offstage(
            offstage: hidden,
            child: const Offstage(
              offstage: false,
              child: VelaSkeletonShimmer(active: true, child: _tile),
            ),
          ),
        ),
      );
      expect(tester.binding.transientCallbackCount, hidden ? 0 : 1);
    }
  });

  testWidgets('a focused page-down handler can interrupt an active wheel spring', (
    tester,
  ) async {
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    await tester.pumpWidget(
      _host(
        VelaSmoothWheelScroll(
          controller: scroll,
          child: Focus(
            autofocus: true,
            onKeyEvent: (_, event) {
              if (event is KeyDownEvent &&
                  event.logicalKey == LogicalKeyboardKey.pageDown) {
                scroll.jumpTo(600);
                return KeyEventResult.handled;
              }
              return KeyEventResult.ignored;
            },
            child: ListView(controller: scroll, children: const [SizedBox(height: 2400)]),
          ),
        ),
      ),
    );
    await tester.pump();
    tester.binding.handlePointerEvent(
      const PointerScrollEvent(position: Offset(70, 80), scrollDelta: Offset(0, 160)),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(scroll.offset, inExclusiveRange(0, 160));
    await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
    await tester.pumpAndSettle();
    expect(scroll.offset, 600);
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('disabled motion and invalid geometry do not capture', (tester) async {
    final flight = VelaPosterFlightController();
    addTearDown(flight.dispose);
    for (final flag in ['lite', 'system', 'invalid']) {
      final key = GlobalKey();
      await tester.pumpWidget(
        _host(
          Center(
            child: SizedBox.square(key: key, dimension: flag == 'invalid' ? 0 : 80),
          ),
          lite: flag == 'lite',
          system: flag == 'system',
        ),
      );
      expect(
        flight.captureSource(workKey: 'work', sourceContext: key.currentContext!),
        0,
      );
    }
  });

  testWidgets(
    'real ListView resolves once, accumulates, reverses, clamps and lets drag take over',
    (tester) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      int taps = 0;
      Widget list(String mode) => _host(
        VelaSmoothWheelScroll(
          enabled: mode != 'disabled',
          controller: controller,
          child: ListView.builder(
            controller: controller,
            itemCount: 100,
            itemExtent: 50,
            itemBuilder: (_, _) => GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => taps++,
              child: _tile,
            ),
          ),
        ),
        lite: mode == 'lite',
        reduced: mode == 'reduced',
      );
      void wheel(double dy) => tester.binding.handlePointerEvent(
        PointerScrollEvent(
          kind: PointerDeviceKind.mouse,
          position: const Offset(50, 100),
          scrollDelta: Offset(0, dy),
        ),
      );
      await tester.pumpWidget(list('active'));
      await tester.tapAt(const Offset(50, 100));
      expect(taps, 1);
      wheel(120);
      expect(controller.offset, 0);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(controller.offset, inExclusiveRange(0, 120));
      wheel(120);
      await tester.pumpAndSettle();
      expect(controller.offset, 240);
      wheel(150);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      final pivot = controller.offset;
      wheel(-90);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      expect(controller.offset, lessThan(pivot));
      await tester.pumpAndSettle();
      expect(controller.offset, closeTo(pivot - 90, .001));
      wheel(10000);
      await tester.pumpAndSettle();
      expect(controller.offset, controller.position.maxScrollExtent);
      wheel(-10000);
      await tester.pumpAndSettle();
      expect(controller.offset, 0);
      final pad = await tester.createGesture(kind: PointerDeviceKind.trackpad);
      const point = Offset(120, 300);
      await pad.panZoomStart(point);
      await pad.panZoomUpdate(point, pan: const Offset(0, -50));
      await pad.panZoomUpdate(point, pan: const Offset(0, -130));
      expect(controller.offset, greaterThan(0));
      await pad.panZoomEnd();
      await tester.pumpAndSettle();
      controller.jumpTo(0);
      await tester.dragFrom(const Offset(120, 300), const Offset(0, -180));
      await tester.pumpAndSettle();
      expect(controller.offset, greaterThan(0));
      for (final mode in ['disabled', 'lite', 'reduced']) {
        await tester.pumpWidget(list(mode));
        final before = controller.offset;
        wheel(80);
        expect(controller.offset, before + 80);
        await tester.pumpAndSettle();
        expect(tester.binding.transientCallbackCount, 0);
      }
    },
  );
}
