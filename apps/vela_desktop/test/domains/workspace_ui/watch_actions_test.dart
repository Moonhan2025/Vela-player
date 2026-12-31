// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/workspace.dart';

void main() {
  for (final theme in VelaSurfaceTheme.values) {
    testWidgets('continue shelf separates details and resume for $theme', (
      tester,
    ) async {
      final actions = <String>[];
      final tokens = VelaVisualTokens.fromPreferences(
        AppearancePreferences(surfaceTheme: theme),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: VelaAppearanceScope(
            tokens: tokens,
            child: Scaffold(
              body: SizedBox(
                width: 162,
                height: 306,
                child: WorkspaceContinueCard(
                  model: const WorkspaceContinueCardModel(
                    seriesCanonicalId: 'test',
                    title: '示例 第二季',
                    sourceLabel: '家庭服务器',
                    action: SeriesPlaybackAction.online(
                      state: SeriesPlaybackState.watching,
                      progress: 0.3,
                      label: '第 7 集 · 30%',
                      startPositionMs: 605000,
                    ),
                  ),
                  onQuickPlay: () => actions.add('resume'),
                  onOpenDrawer: () => actions.add('drawer'),
                  onTap: () => actions.add('details'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('示例 第二季'));
      expect(actions, ['details']);
      final quick = find.byKey(const ValueKey('continue-quick-play'));
      expect(quick, findsOneWidget);
      final tooltip = tester.widget<Tooltip>(
        find.descendant(of: quick, matching: find.byType(Tooltip)),
      );
      for (final token in ['示例 第二季', '第 7 集', '家庭服务器', '10:05']) {
        expect(tooltip.message, contains(token));
      }
      await tester.tap(quick);
      expect(actions, ['details', 'resume']);
      Focus.of(tester.element(find.text('第 7 集 · 30%'))).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      expect(actions, ['details', 'resume', 'resume', 'resume']);
      expect(tester.takeException(), isNull);
    });
  }
}
