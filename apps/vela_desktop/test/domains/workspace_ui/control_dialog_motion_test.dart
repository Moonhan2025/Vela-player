// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/control_center/control_center_widgets.dart';

void main() {
  for (final system in [false, true]) {
    for (final app in [false, true]) {
      testWidgets(
        'dialog opening, reverse, return focus, system=$system app=$app',
        (tester) async {
          final tokens = VelaVisualTokens.fromPreferences(
            AppearancePreferences(reduceMotion: app),
          );
          final focus = FocusNode();
          addTearDown(focus.dispose);
          int closed = 0;
          await tester.pumpWidget(
            MaterialApp(
              home: MediaQuery(
                data: MediaQueryData(disableAnimations: system),
                child: VelaAppearanceScope(
                  tokens: tokens,
                  child: Scaffold(
                    body: Builder(
                      builder: (context) => TextButton(
                        focusNode: focus,
                        autofocus: true,
                        onPressed: () async {
                          await showControlCenterDialog<void>(
                            context: context,
                            builder: (ctx) => TextButton(
                              onPressed: () => Navigator.of(ctx).pop(),
                              child: const Text('close'),
                            ),
                          );
                          closed++;
                        },
                        child: const Text('open'),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          for (var i = 1; i <= 2; i++) {
            focus.requestFocus();
            await tester.pump();
            await tester.tap(find.text('open'));
            await tester.pump();
            final route =
                ModalRoute.of(tester.element(find.text('close')))!
                    as TransitionRoute;
            expect(
              route.transitionDuration,
              Duration(milliseconds: system || app ? 0 : 150),
            );
            if (i == 1) {
              await tester.pumpAndSettle();
              await tester.tap(find.text('close'));
            } else {
              await tester.pump(const Duration(milliseconds: 35));
              await tester.binding.handlePopRoute();
            }
            await tester.pumpAndSettle();
            expect(find.text('close'), findsNothing);
            expect(closed, i);
            expect(focus.hasFocus, isTrue);
          }
        },
      );
    }
  }
}
