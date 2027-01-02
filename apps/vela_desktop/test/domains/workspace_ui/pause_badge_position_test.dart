import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/shell/pause_badge_position.dart';
import 'package:vela_desktop/src/ui/shell/shell_stage_badges.dart';

const _key = ValueKey<String>('stage-paused-badge');
final _badge = find.byKey(_key);

Widget _stage({
  required bool osd,
  bool original = false,
  bool system = false,
  bool reduced = false,
  bool active = true,
  bool paused = true,
  VisualQualityTier quality = VisualQualityTier.balanced,
  VelaSurfaceTheme theme = VelaSurfaceTheme.chromaticDark,
  FocusNode? focus,
  VoidCallback? tap,
  double textScale = 1,
}) {
  final child = ShellPausedBadge(key: _key, onTap: tap ?? () {});
  return MediaQuery(
    data: MediaQueryData(
      disableAnimations: system,
      textScaler: TextScaler.linear(textScale),
    ),
    child: Directionality(
      textDirection: TextDirection.ltr,
      child: VelaAppearanceScope(
        tokens: VelaVisualTokens.fromPreferences(
          AppearancePreferences(
            surfaceTheme: theme,
            qualityTier: quality,
            reduceMotion: reduced,
          ),
        ),
        child: TickerMode(
          enabled: active,
          child: Stack(
            fit: StackFit.expand,
            children: [
              Focus(focusNode: focus, child: const SizedBox.expand()),
              if (paused)
                if (original)
                  // P24 vela_shell_page.dart, same builder output and child.
                  AnimatedPositioned(
                    duration: const Duration(milliseconds: 200),
                    curve: Curves.easeOutCubic,
                    right: 25,
                    bottom: osd ? 94 : 12,
                    child: child,
                  )
                else
                  PauseBadgePosition(osdVisible: osd, child: child),
            ],
          ),
        ),
      ),
    ),
  );
}

double _bottom(WidgetTester t) =>
    t.getRect(find.byType(Stack)).bottom - t.getRect(_badge).bottom;

double _alpha(WidgetTester t) => t
    .widget<FadeTransition>(
      find.descendant(of: _badge, matching: find.byType(FadeTransition)).first,
    )
    .opacity
    .value;

void main() {
  for (final system in [false, true]) {
    testWidgets(
      'P24 moves despite reduced motion; first adapted frame settles, system=$system',
      (t) async {
        for (final original in [true, false]) {
          Widget host(bool osd) => _stage(
            osd: osd,
            original: original,
            reduced: !system,
            system: system,
          );
          await t.pumpWidget(host(true));
          expect(_bottom(t), 94);
          expect(_alpha(t), 1);
          await t.pumpWidget(host(false));
          final first = _bottom(t);
          final pending = t.binding.transientCallbackCount;
          await t.pump(const Duration(milliseconds: 50));
          final later = _bottom(t);
          debugPrint(
            'pause system=$system original=$original bottom at 0/50ms='
            '$first/$later pending=$pending',
          );
          if (original) {
            expect(first, 94);
            expect(later, inExclusiveRange(12, 94));
            expect(pending, greaterThan(0));
          } else {
            expect(first, 12);
            expect(later, 12);
            expect(pending, 0);
            await t.pumpWidget(host(true));
            expect(_bottom(t), 94);
            expect(t.binding.transientCallbackCount, 0);
          }
          await t.pumpAndSettle();
          await t.pumpWidget(const SizedBox.shrink());
        }
      },
    );

    testWidgets(
      'reducing mid-flight snaps without remount or a replay, system=$system',
      (t) async {
        for (final original in [true, false]) {
          await t.pumpWidget(_stage(osd: false, original: original));
          await t.pumpAndSettle();
          final identity = t.state(_badge);
          await t.pumpWidget(_stage(osd: true, original: original));
          await t.pump(const Duration(milliseconds: 45));
          final partial = _bottom(t);
          expect(partial, inExclusiveRange(12, 94));
          await t.pumpWidget(
            _stage(
              osd: true,
              original: original,
              system: system,
              reduced: !system,
            ),
          );
          expect(t.state(_badge), same(identity));
          expect(_bottom(t), original ? partial : 94);
          if (!original) expect(t.binding.transientCallbackCount, 0);
          await t.pumpWidget(_stage(osd: true, original: original));
          expect(t.state(_badge), same(identity));
          expect(_alpha(t), 1);
          await t.pump(const Duration(milliseconds: 30));
          if (original) {
            expect(_bottom(t), inExclusiveRange(partial, 94));
          } else {
            expect(_bottom(t), 94);
            expect(t.binding.transientCallbackCount, 0);
          }
          await t.pumpWidget(const SizedBox.shrink());
        }
      },
    );
  }

  testWidgets('normal travel and rapid reversal keep the P24 trajectory', (
    t,
  ) async {
    final reference = <double>[];
    for (final original in [true, false]) {
      final actual = <double>[];
      await t.pumpWidget(_stage(osd: true, original: original));
      await t.pumpAndSettle();
      await t.pumpWidget(_stage(osd: false, original: original));
      for (final ms in [0, 25, 50, 25]) {
        await t.pump(Duration(milliseconds: ms));
        actual.add(_bottom(t));
      }
      final midpoint = 94 - 82 * Curves.easeOutCubic.transform(.5);
      expect(actual.last, closeTo(midpoint, .001));
      await t.pumpWidget(_stage(osd: true, original: original));
      expect(_bottom(t), closeTo(midpoint, .001));
      for (final ms in [25, 75, 99, 1]) {
        await t.pump(Duration(milliseconds: ms));
        actual.add(_bottom(t));
      }
      expect(actual.last, 94);
      if (original) {
        reference.addAll(actual);
      } else {
        for (var i = 0; i < reference.length; i++) {
          expect(actual[i], closeTo(reference[i], .001));
        }
      }
      await t.pumpWidget(const SizedBox.shrink());
    }
    expect(t.binding.transientCallbackCount, 0);
  });

  testWidgets('transparent first frame does not hit the watermark', (t) async {
    for (final original in [true, false]) {
      var taps = 0;
      await t.pumpWidget(
        _stage(osd: true, original: original, tap: () => taps++),
      );
      expect(_alpha(t), 0);
      final center = t.getCenter(_badge);
      await t.tapAt(center);
      debugPrint('pause entry opacity=0 original=$original taps=$taps');
      expect(taps, original ? 1 : 0);
      await t.pumpAndSettle();
      expect(_alpha(t), 1);
      await t.tapAt(center);
      expect(taps, original ? 2 : 1);
      await t.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets(
    'hidden or disabled badge releases old hit area and preserves stage focus',
    (t) async {
      final focus = FocusNode();
      addTearDown(focus.dispose);
      var taps = 0;
      Widget host({bool active = true, bool paused = true, bool osd = true}) =>
          _stage(
            osd: osd,
            tap: () => taps++,
            active: active,
            paused: paused,
            focus: focus,
          );
      await t.pumpWidget(host());
      focus.requestFocus();
      await t.pumpAndSettle();
      expect(focus.hasPrimaryFocus, isTrue);
      final old = t.getCenter(_badge);
      await t.pumpWidget(host(osd: false));
      await t.pump(const Duration(milliseconds: 100));
      final moving = t.getCenter(_badge);
      await t.tapAt(old, kind: PointerDeviceKind.mouse);
      expect(taps, 0);
      await t.tapAt(moving, kind: PointerDeviceKind.mouse);
      expect(taps, 1);
      final pending = await t.startGesture(moving);
      await t.pumpWidget(host(active: false, osd: false));
      await pending.up();
      await t.pumpAndSettle();
      expect(_badge, findsNothing);
      expect(t.binding.transientCallbackCount, 0);
      await t.tapAt(moving);
      expect(taps, 1);
      await t.pumpWidget(host(osd: false));
      expect(_bottom(t), 12);
      await t.pumpAndSettle();
      await t.tap(_badge);
      expect(taps, 2);
      final corner = t.getCenter(_badge);
      await t.pumpWidget(host(paused: false));
      expect(_badge, findsNothing);
      await t.tapAt(corner);
      expect(taps, 2);
      expect(focus.hasPrimaryFocus, isTrue);
    },
  );

  testWidgets(
    'narrow stage and DPI changes retain right edge, tap box and normal timing',
    (t) async {
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      for (final theme in VelaSurfaceTheme.values) {
        for (final tier in VisualQualityTier.values) {
          final dpr = [1.0, 1.5, 2.0][tier.index];
          t.view.devicePixelRatio = dpr;
          t.view.physicalSize = Size(320 * dpr, 200 * dpr);
          Widget host(bool osd) =>
              _stage(osd: osd, quality: tier, theme: theme, textScale: 2);
          await t.pumpWidget(host(true));
          await t.pumpAndSettle();
          expect(t.getRect(_badge), const Rect.fromLTWH(237, 50, 58, 56));
          await t.pumpWidget(host(false));
          await t.pump(const Duration(milliseconds: 100));
          expect(_bottom(t), inExclusiveRange(12, 94));
          await t.pump(const Duration(milliseconds: 100));
          expect(t.getRect(_badge), const Rect.fromLTWH(237, 132, 58, 56));
          expect(t.takeException(), isNull);
          await t.pumpWidget(const SizedBox.shrink());
        }
      }
    },
  );
}
