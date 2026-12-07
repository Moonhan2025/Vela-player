import 'package:flutter/gestures.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/home_matrix_background.dart';

Widget _hostMatrix({
  bool reduceMotion = false,
  bool oledPureBlack = false,
}) {
  final tokens = VelaVisualTokens.fromPreferences(
    AppearancePreferences(
      reduceMotion: reduceMotion,
      oledPureBlack: oledPureBlack,
    ),
  );
  return MaterialApp(
    home: VelaAppearanceScope(
      tokens: tokens,
      child: const Scaffold(
        body: SizedBox.expand(
          child: HomeMatrixBackground(
            child: SizedBox.expand(),
          ),
        ),
      ),
    ),
  );
}

void main() {
  group('HomeMatrixBackground concurrent ripple & 0% idle wakeup', () {
    testWidgets(
      'rapid consecutive taps keep ripple active without dismissed self-kill and stop cleanly after 700ms',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(800, 600));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(_hostMatrix());
        final state = tester.state<HomeMatrixBackgroundState>(
          find.byType(HomeMatrixBackground),
        );
        expect(state.isAnimating, isFalse);
        expect(state.activeRippleOrigin, isNull);
        expect(state.activeRippleCount, 0);
        expect(tester.binding.transientCallbackCount, 0);

        // First tap starts ripple at (120, 140).
        await tester.tapAt(const Offset(120, 140));
        await tester.pump();
        expect(state.isAnimating, isTrue);
        expect(state.activeRippleCount, 1);
        expect(state.activeRippleOrigin, const Offset(120, 140));

        // Second tap 150ms later must NOT self-kill via AnimationStatus.dismissed.
        await tester.pump(const Duration(milliseconds: 150));
        await tester.tapAt(const Offset(360, 280));
        await tester.pump();
        expect(state.isAnimating, isTrue);
        expect(state.activeRippleCount, 2);
        expect(state.activeRippleOrigin, const Offset(360, 280));

        // First ripple expires around 700ms, second ripple still runs until 150+700=850ms.
        await tester.pump(const Duration(milliseconds: 600));
        expect(state.isAnimating, isTrue);
        expect(state.activeRippleCount, 1);
        expect(state.activeRippleOrigin, const Offset(360, 280));

        // After the second ripple completes, ticker stops cleanly for 0% idle wakeup.
        await tester.pump(const Duration(milliseconds: 200));
        expect(state.isAnimating, isFalse);
        expect(state.activeRippleCount, 0);
        expect(state.activeRippleOrigin, isNull);
        expect(tester.binding.transientCallbackCount, 0);
      },
    );

    testWidgets(
      '5 rapid taps cap concurrent ripple slots at 3, evicting oldest, then stop at 0 Hz',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(800, 600));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(_hostMatrix());
        final state = tester.state<HomeMatrixBackgroundState>(
          find.byType(HomeMatrixBackground),
        );

        final points = <Offset>[
          const Offset(80, 100),
          const Offset(160, 140),
          const Offset(240, 180),
          const Offset(320, 220),
          const Offset(400, 260),
        ];

        for (var i = 0; i < points.length; i++) {
          await tester.tapAt(points[i]);
          await tester.pump();
          if (i < points.length - 1) {
            await tester.pump(const Duration(milliseconds: 60));
          }
        }

        expect(state.isAnimating, isTrue);
        expect(state.activeRippleCount, 3);
        expect(state.activeRippleOrigin, points.last);

        // 480ms after the 5th tap (t = 240 + 480 = 720ms):
        // tap 3 (t=120) expires at 820ms, tap 4 (t=180) at 880ms, tap 5 (t=240) at 940ms.
        await tester.pump(const Duration(milliseconds: 520));
        expect(state.isAnimating, isTrue);
        expect(state.activeRippleCount, 3);

        // Advance past tap 3 & 4 expiration (t = 240 + 660 = 900ms) -> only tap 5 remains.
        await tester.pump(const Duration(milliseconds: 140));
        expect(state.isAnimating, isTrue);
        expect(state.activeRippleCount, 1);
        expect(state.activeRippleOrigin, points.last);

        // Advance past tap 5 expiration (t > 940ms) -> 0 slots, ticker stopped.
        await tester.pump(const Duration(milliseconds: 100));
        expect(state.isAnimating, isFalse);
        expect(state.activeRippleCount, 0);
        expect(state.activeRippleOrigin, isNull);
        expect(tester.binding.transientCallbackCount, 0);
      },
    );

    testWidgets(
      'toggling reduceMotion or oledPureBlack mid-ripple immediately clears and stops ticker',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(800, 600));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(_hostMatrix());
        final state = tester.state<HomeMatrixBackgroundState>(
          find.byType(HomeMatrixBackground),
        );

        await tester.tapAt(const Offset(100, 100));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        await tester.tapAt(const Offset(240, 200));
        await tester.pump();
        expect(state.isAnimating, isTrue);
        expect(state.activeRippleCount, 2);

        // Enable reduceMotion mid-ripple -> immediate stop & clear.
        await tester.pumpWidget(_hostMatrix(reduceMotion: true));
        await tester.pump();
        expect(state.isAnimating, isFalse);
        expect(state.activeRippleCount, 0);
        expect(state.activeRippleOrigin, isNull);
        expect(tester.binding.transientCallbackCount, 0);

        // Restore full motion, start ripple, then enable oledPureBlack mid-ripple.
        await tester.pumpWidget(_hostMatrix());
        await tester.pump();
        await tester.tapAt(const Offset(160, 180));
        await tester.pump();
        expect(
          tester.state<HomeMatrixBackgroundState>(
            find.byType(HomeMatrixBackground),
          ).isAnimating,
          isTrue,
        );

        await tester.pumpWidget(_hostMatrix(oledPureBlack: true));
        await tester.pump();
        expect(
          find.byKey(const ValueKey<String>('empty-stage-precision-grid')),
          findsNothing,
        );
        expect(tester.binding.transientCallbackCount, 0);
      },
    );

    testWidgets(
      'mouse hover keeps 0% idle wakeup',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(800, 600));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(_hostMatrix());
        final state = tester.state<HomeMatrixBackgroundState>(
          find.byType(HomeMatrixBackground),
        );

        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: const Offset(10, 10));
        addTearDown(mouse.removePointer);
        await mouse.moveTo(const Offset(320, 240));
        await tester.pump();

        expect(state.isAnimating, isFalse);
        expect(state.activeRippleCount, 0);
        expect(state.activeRippleOrigin, isNull);
        expect(tester.binding.transientCallbackCount, 0);
      },
    );
  });
}
