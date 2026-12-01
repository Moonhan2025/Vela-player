// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/enhancement_status_capsule.dart';

import 'control_center_ui_test.dart';

void main() {
  group('EnhancementStatusCapsule', () {
    testWidgets('renders five activation states with distinct keys and copy', (
      WidgetTester tester,
    ) async {
      final cases = <(EnhancementActivation, String)>[
        (EnhancementActivation.disabled, '增强已关闭'),
        (EnhancementActivation.notConfigured, '未配置增强运行时'),
        (EnhancementActivation.blocked, '增强已回退原画直通'),
        (EnhancementActivation.active, 'S1 超分 + RIFE 4.26 已启用'),
        (
          EnhancementActivation.bypassed,
          EnhancementStatus.sourceOutOfRangeMessage,
        ),
      ];

      for (final (activation, headline) in cases) {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Center(
                child: EnhancementStatusCapsule(
                  status: testEnhancementStatus(activation: activation),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(
          find.byKey(
            ValueKey<String>('enhancement-status-capsule-${activation.name}'),
          ),
          findsOneWidget,
          reason: 'capsule key for ${activation.name}',
        );
        expect(find.text(headline), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    });

    testWidgets('tapping delegates to the injected callback', (
      WidgetTester tester,
    ) async {
      var taps = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: EnhancementStatusCapsule(
                status: testEnhancementStatus(
                  activation: EnhancementActivation.notConfigured,
                ),
                onTap: () => taps++,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.tap(
        find.byKey(
          const ValueKey<String>('enhancement-status-capsule-notConfigured'),
        ),
      );
      await tester.pump();
      expect(taps, 1);
    });

    testWidgets('shrinks with an ellipsis inside a narrow Wrap', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 150,
                child: Wrap(
                  children: <Widget>[
                    EnhancementStatusCapsule(
                      status: testEnhancementStatus(
                        activation: EnhancementActivation.active,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    test('activation colours stay stable and distinct', () {
      expect(
        enhancementActivationColor(EnhancementActivation.active),
        isNot(enhancementActivationColor(EnhancementActivation.bypassed)),
      );
      expect(
        enhancementActivationColor(EnhancementActivation.blocked),
        enhancementActivationColor(EnhancementActivation.bypassed),
      );
      expect(
        enhancementActivationColor(EnhancementActivation.disabled),
        isNot(enhancementActivationColor(EnhancementActivation.ready)),
      );
    });
  });
}