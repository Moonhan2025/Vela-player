import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/ui/motion/vela_smooth_wheel_scroll.dart';

import 'wheel_lifecycle_test.dart' show host;

void main() {
  for (final mode in ['unmount', 'touch', 'trackpad', 'driven']) {
    testWidgets('active wheel yields without stale ticks: $mode', (t) async {
      const p = Offset(120, 240);
      const frame = Duration(microseconds: 8333);
      final c = ScrollController(initialScrollOffset: 600, keepScrollOffset: false);
      addTearDown(c.dispose);
      int starts = 0, updates = 0, ends = 0;
      final offsets = <double>[];
      c.addListener(() => offsets.add(c.offset));
      await t.pumpWidget(host(NotificationListener<ScrollNotification>(
        onNotification: (n) {
          if (n.depth != 0) return false;
          if (n is ScrollStartNotification) starts++;
          if (n is ScrollUpdateNotification) updates++;
          if (n is ScrollEndNotification) ends++;
          return false;
        },
        child: VelaSmoothWheelScroll(
          controller: c,
          child: ListView(
            controller: c,
            physics: const ClampingScrollPhysics(),
            children: const [SizedBox(height: 6000)],
          ),
        ),
      )));
      void wheel(double delta) => t.binding.handlePointerEvent(
        PointerScrollEvent(
          kind: PointerDeviceKind.mouse,
          position: p,
          scrollDelta: Offset(0, delta),
        ),
      );
      wheel(480);
      await t.pump();
      await t.pump(const Duration(milliseconds: 35));
      final pivot = c.offset;
      expect(pivot, inExclusiveRange(600, 1080));
      expect([starts, ends], [1, 0], reason: 'wheel activity must be live');
      expect(updates, greaterThan(0));
      expect(c.position.isScrollingNotifier.value, isTrue);
      // Leave a same-direction retarget pending across the handoff.
      wheel(40);
      expect(c.offset, pivot);
      expect(c.position.isScrollingNotifier.value, isTrue);
      final mark = offsets.length;
      debugPrint('TAKEOVER mode=$mode pivot=$pivot starts=$starts updates=$updates ends=$ends');
      if (mode == 'unmount') {
        await t.pumpWidget(const SizedBox.shrink());
        expect(c.hasClients, isFalse);
        await t.pump(frame);
        await t.pump(const Duration(seconds: 1));
        expect(offsets.length, mark);
        expect(t.takeException(), isNull);
        expect(t.binding.transientCallbackCount, 0);
        return;
      }

      if (mode == 'driven') {
        // Replace the activity without a pointer event, exercising ended.
        final done = c.animateTo(
          pivot - 160,
          duration: const Duration(milliseconds: 160),
          curve: Curves.linear,
        );
        await t.pump();
        for (var i = 1; i <= 3; i++) {
          await t.pump(const Duration(milliseconds: 40));
          expect(c.offset, closeTo(pivot - 40 * i, .001));
          expect(c.position.isScrollingNotifier.value, isTrue);
        }
        await t.pumpAndSettle(frame);
        await done;
        expect(c.offset, closeTo(pivot - 160, .001));
      } else {
        final pad = mode == 'trackpad';
        final g = await t.createGesture(
          kind: pad ? PointerDeviceKind.trackpad : PointerDeviceKind.touch,
        );
        if (pad) {
          await g.panZoomStart(p);
          await g.panZoomUpdate(p, pan: const Offset(0, 60));
        } else {
          await g.down(p);
          await g.moveBy(const Offset(0, 60));
        }
        // The initial movement crosses drag slop. Apply a known second delta.
        final before = c.offset;
        if (pad) {
          await g.panZoomUpdate(p, pan: const Offset(0, 97));
        } else {
          await g.moveBy(const Offset(0, 37));
        }
        final held = c.offset;
        expect(held, closeTo(before - 37, .001));
        expect(held, lessThan(pivot));
        expect(c.position.isScrollingNotifier.value, isTrue);
        for (var i = 0; i < 5; i++) {
          await t.pump(frame);
          expect(c.offset, held, reason: 'old spring must not resume');
        }
        if (pad) {
          await g.panZoomEnd();
        } else {
          await g.up();
        }
        await t.pumpAndSettle(frame);
      }
      var last = pivot;
      for (final offset in offsets.skip(mark)) {
        expect(offset, lessThanOrEqualTo(last + .001));
        last = offset;
      }
      final settled = c.offset;
      expect(settled, lessThan(pivot));
      expect(c.position.isScrollingNotifier.value, isFalse);
      expect(ends, starts);
      await t.pump(const Duration(seconds: 1));
      expect(c.offset, settled);
      expect(t.binding.transientCallbackCount, 0);
      expect(t.takeException(), isNull);
      debugPrint('RETIRED mode=$mode end=$settled starts=$starts ends=$ends');
    });
  }
}
