// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_view.dart';

void main() {
  for (final preview in [true, false]) {
    testWidgets(
      'only viewport rows mounted, final row reachable (preview $preview)',
      (t) async {
        await t.pumpWidget(
          MaterialApp(
            home: VelaAppearanceScope(
              tokens: VelaVisualTokens.fromPreferences(
                AppearancePreferences.defaults,
              ),
              child: Scaffold(
                body: StreamRuleView(
                  model: StreamRuleManagerViewModel(
                    preview: preview
                        ? StreamRuleImportPreview(
                            entries: List.generate(
                              100,
                              (i) => StreamRuleImportPreviewEntry(
                                disposition: StreamRuleImportDisposition.added,
                                name: 'Rule $i',
                              ),
                            ),
                          )
                        : null,
                    rules: preview
                        ? []
                        : List.generate(
                            100,
                            (i) => StreamRuleEntryViewData(
                              ruleId: 'r$i',
                              name: 'Rule $i',
                            ),
                          ),
                  ),
                ),
              ),
            ),
          ),
        );
        final key = ValueKey(
          preview ? 'stream-rule-preview-entry-99' : 'stream-rule-row-r99',
        );
        expect(find.byKey(key, skipOffstage: false), findsNothing);
        final last = find.byKey(key);
        expect(last, findsNothing);
        await t.scrollUntilVisible(
          last,
          600,
          scrollable: find.byType(Scrollable).first,
          maxScrolls: 100,
        );
        expect(last, findsOneWidget);
      },
    );
  }
}
