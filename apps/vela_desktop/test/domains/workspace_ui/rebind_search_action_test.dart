// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:flutter/services.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/index.dart'
    show VelaPlayerController;
import 'package:vela_desktop/src/media/bangumi/index.dart'
    show RecentWatchEntry;
import 'package:vela_desktop/src/ui/bangumi_rebind_dialog.dart';

class _Controller implements VelaPlayerController {
  final requests = <String>[];
  int stopped = 0;
  @override
  Future<List<BangumiSubjectCandidate>> searchBangumiAnime(
    String keyword, {
    Future<void>? abortTrigger,
  }) async {
    requests.add(keyword);
    await abortTrigger;
    stopped++;
    return const [];
  }

  @override
  Null manualBangumiBindingForRecent(RecentWatchEntry entry) => null;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  for (final theme in VelaSurfaceTheme.values) {
    testWidgets('search action, IME escape and cancellation $theme', (
      tester,
    ) async {
      final t = VelaVisualTokens.fromPreferences(
        AppearancePreferences(surfaceTheme: theme, reduceMotion: true),
      );
      final controller = _Controller();
      final entry = RecentWatchEntry(
        displayTitle: 'Show',
        locator: 'Show.mkv',
        episodeKey: 'ep1',
        lastPosition: Duration.zero,
        duration: Duration.zero,
        lastOpenedAt: DateTime(2027),
      );
      final node = FocusNode();
      addTearDown(node.dispose);
      await tester.binding.setSurfaceSize(const Size(720, 740));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                focusNode: node,
                autofocus: true,
                onPressed: () => showDialog<bool>(
                  context: context,
                  builder: (_) => VelaAppearanceScope(
                    tokens: t,
                    child: BangumiRebindDialog(
                      controller: controller,
                      entry: entry,
                    ),
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('open'));
      // The fake stays pending until aborted. The spinner never settles.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      final button = find.widgetWithText(FilledButton, '搜索');
      final style = tester.widget<FilledButton>(button).style!;
      expect(
        style.backgroundColor!.resolve({WidgetState.pressed}),
        t.actionAccentColor,
      );
      expect(
        style.foregroundColor!.resolve({WidgetState.focused}),
        t.onActionAccentColor,
      );
      final editor = tester
          .widget<TextField>(find.byType(TextField))
          .controller!;
      editor.value = const TextEditingValue(
        text: 'n',
        selection: TextSelection.collapsed(offset: 1),
        composing: TextRange(start: 0, end: 1),
      );
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(BangumiRebindDialog), findsOneWidget);
      expect(controller.stopped, 0);
      await tester.enterText(find.byType(TextField), '新关键词');
      await tester.tap(button);
      await tester.pump();
      expect(controller.requests, hasLength(2));
      expect(controller.requests.last, '新关键词');
      expect(controller.stopped, 1);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(BangumiRebindDialog), findsNothing);
      expect(controller.stopped, 2);
      expect(node.hasFocus, isTrue);
    });
  }
}
