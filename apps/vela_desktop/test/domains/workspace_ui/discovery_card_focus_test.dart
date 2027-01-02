import 'dart:ui' show PointerDeviceKind;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery/cards.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery/models.dart';

void main() {
  const subject = BangumiSubjectCandidate(id: 7, name: 'Summer', nameCn: '夏');
  for (final calendar in [false, true]) {
    testWidgets(
      'visible, separate keyboard targets and single activation (calendar=$calendar)',
      (tester) async {
        final tokens = VelaVisualTokens.fromPreferences(
          AppearancePreferences(
            surfaceTheme: calendar
                ? VelaSurfaceTheme.chromaticLight
                : VelaSurfaceTheme.chromaticDark,
            reduceMotion: !calendar,
          ),
        );
        var opened = 0;
        var toggled = 0;
        Widget page(bool allow) {
          void open() => opened++;
          void toggle() => toggled++;
          return MaterialApp(
            home: VelaAppearanceScope(
              tokens: tokens,
              child: Scaffold(
                body: Center(
                  child: SizedBox(
                    width: calendar ? 360 : 180,
                    child: calendar
                        ? CalendarHorizontalCard(
                            subject: subject,
                            tokens: tokens,
                            isFavorite: false,
                            onOpen: open,
                            onToggleFavorite: allow ? toggle : null,
                          )
                        : SubjectCard(
                            section: StreamDiscoverySection.popular,
                            subject: subject,
                            tokens: tokens,
                            isFavorite: false,
                            onOpen: open,
                            onToggleFavorite: allow ? toggle : null,
                          ),
                  ),
                ),
              ),
            ),
          );
        }

        await tester.pumpWidget(page(true));
        await tester.pumpAndSettle();
        final icon = find.byIcon(Icons.favorite_border_rounded);
        final main = calendar
            ? find.text('夏')
            : find.byIcon(Icons.movie_outlined);
        void checkRing(Finder item) {
          final rings = find.ancestor(
            of: item,
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is DecoratedBox &&
                  widget.position == DecorationPosition.foreground &&
                  widget.decoration is BoxDecoration &&
                  (widget.decoration as BoxDecoration).border?.top.color ==
                      tokens.focusRingColor,
            ),
          );
          expect(rings, findsOneWidget);
        }

        void visible() {
          expect(icon, findsOneWidget);
          expect(icon.hitTestable(), findsOneWidget);
          expect(tester.widget<Icon>(icon).color!.a, greaterThan(0));
          for (final fade in tester.widgetList<AnimatedOpacity>(
            find.ancestor(of: icon, matching: find.byType(AnimatedOpacity)),
          )) {
            expect(fade.opacity, greaterThan(0));
          }
        }

        Future<void> hold(LogicalKeyboardKey key) async {
          await tester.sendKeyDownEvent(key);
          await tester.sendKeyRepeatEvent(key);
          await tester.sendKeyUpEvent(key);
          await tester.pumpAndSettle();
        }

        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        checkRing(main);
        await hold(LogicalKeyboardKey.enter);
        expect([opened, toggled], [1, 0]);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        checkRing(icon);
        visible();
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: tester.getCenter(icon));
        await mouse.moveTo(const Offset(1, 1));
        await tester.pumpAndSettle();
        checkRing(icon);
        visible();
        await mouse.removePointer();
        await hold(LogicalKeyboardKey.space);
        expect([opened, toggled], [1, 1]);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.pumpAndSettle();
        checkRing(main);
        visible();
        await tester.tap(icon);
        await tester.pumpAndSettle();
        expect([opened, toggled], [1, 2]);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        await tester.pumpWidget(page(false));
        await tester.pumpAndSettle();
        expect(icon, findsNothing);
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pumpAndSettle();
        expect(toggled, 2);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
