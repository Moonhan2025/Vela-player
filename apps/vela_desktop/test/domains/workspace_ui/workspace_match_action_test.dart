// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/index.dart'
    show VelaPlayerController;
import 'package:vela_desktop/src/ui/shell/workspace_shell/bangumi_search_dialog.dart';

class _Results implements VelaPlayerController {
  final queries = <String>[];
  @override
  Future<List<BangumiSubjectCandidate>> searchBangumiAnime(
    String keyword, {
    Future<void>? abortTrigger,
  }) async {
    queries.add(keyword);
    return [BangumiSubjectCandidate(id: 11, name: 'candidate', nameCn: '结果甲')];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  for (final theme in VelaSurfaceTheme.values) {
    testWidgets('match preserves cancel, submit and result $theme', (
      tester,
    ) async {
      final tokens = VelaVisualTokens.fromPreferences(
        AppearancePreferences(surfaceTheme: theme, reduceMotion: true),
      );
      final results = _Results();
      final accepted = <int?>[];
      final node = FocusNode();
      addTearDown(node.dispose);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: VelaAppearanceScope(
            tokens: tokens,
            child: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  autofocus: true,
                  focusNode: node,
                  onPressed: () async {
                    final choice = await showWorkspaceBangumiSearchDialog(
                      context,
                      controller: () => results,
                      initialKeyword: '',
                    );
                    accepted.add(choice?.id);
                  },
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      );
      for (final size in [const Size(480, 600), const Size(1100, 780)]) {
        await tester.binding.setSurfaceSize(size);
        await tester.pumpAndSettle();
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();
        final button = find.widgetWithText(FilledButton, '搜索');
        final style = tester.widget<FilledButton>(button).style!;
        expect(
          style.backgroundColor!.resolve({WidgetState.pressed}),
          tokens.actionAccentColor,
        );
        expect(
          style.foregroundColor!.resolve({WidgetState.focused}),
          tokens.onActionAccentColor,
        );
        if (size.width < 500) {
          final field = find.byType(TextField);
          await tester.tap(field);
          tester
              .widget<TextField>(field)
              .controller!
              .value = const TextEditingValue(
            text: 'snow',
            composing: TextRange(start: 0, end: 4),
            selection: TextSelection.collapsed(offset: 4),
          );
          await tester.pump();
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await tester.pumpAndSettle();
          expect(find.byType(TextField), findsOneWidget);
          expect(accepted, isEmpty);
          await tester.tap(find.byIcon(Icons.close_rounded));
        } else {
          await tester.enterText(find.byType(TextField), '候选');
          await tester.tap(button);
          await tester.pumpAndSettle();
          await tester.tap(find.text('结果甲'));
        }
        await tester.pumpAndSettle();
        expect(node.hasFocus, isTrue);
      }
      expect(accepted, [null, 11]);
      expect(results.queries, ['候选']);
    });
  }
}
