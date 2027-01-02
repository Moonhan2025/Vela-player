// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_view.dart';

void main() {
  for (final surface in VelaSurfaceTheme.values) {
    testWidgets(
      'index filter uses $surface, validates, applies once and cancels',
      (tester) async {
        final tokens = VelaVisualTokens.fromPreferences(
          AppearancePreferences(surfaceTheme: surface, reduceMotion: true),
        );
        final requests = <StreamDiscoveryPageRequest>[];
        await tester.binding.setSurfaceSize(
          Size(tokens.isLight ? 460 : 1120, 900),
        );
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.dark(),
            builder: (context, child) => MediaQuery.withClampedTextScaling(
              minScaleFactor: tokens.isLight ? 1.25 : 1,
              child: child!,
            ),
            home: VelaAppearanceScope(
              tokens: tokens,
              child: Scaffold(
                body: StreamDiscoveryView(
                  initialSection: StreamDiscoverySection.search,
                  hasConfiguredSources: true,
                  onOpenSubject: (_) {},
                  onManageSources: () {},
                  loadSearch: (request) async {
                    requests.add(request);
                    return const StreamDiscoveryPageResult(
                      items: [],
                      status: StreamDiscoveryPageStatus.complete,
                    );
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('筛选'));
        await tester.pumpAndSettle();
        final dialog = find.byType(AlertDialog);
        final fields = find.descendant(
          of: dialog,
          matching: find.byType(TextFormField),
        );
        final theme = Theme.of(tester.element(dialog));
        expect(theme.dialogTheme.backgroundColor, tokens.surfaceColor);
        expect(theme.colorScheme.onSurface, tokens.textPrimaryColor);
        expect(theme.colorScheme.primary, tokens.actionAccentColor);
        expect(fields, findsNWidgets(4));
        await tester.enterText(fields.at(0), '校园、日常；音乐');
        await tester.enterText(fields.at(1), ' TV ');
        await tester.enterText(fields.at(2), '99');
        await tester.enterText(fields.at(3), '11');
        await tester.tap(find.text('应用'));
        await tester.pumpAndSettle();
        expect(find.text('请输入四位年份'), findsOneWidget);
        expect(find.text('评分范围为 0 到 10'), findsOneWidget);
        expect(requests, isEmpty);
        await tester.enterText(fields.at(2), '2024');
        await tester.enterText(fields.at(3), '8.2');
        await tester.tap(find.byType(DropdownButtonFormField<String>));
        await tester.pumpAndSettle();
        await tester.tap(find.text('排名').last);
        await tester.pumpAndSettle();
        await tester.tap(find.text('应用'));
        await tester.pumpAndSettle();
        final request = requests.single;
        expect(request.query, isEmpty);
        final filters = request.filters!;
        expect(filters.tagGroups, [
          ['校园', '日常'],
          ['音乐'],
        ]);
        expect(filters.platform, 'TV');
        expect(filters.minScore, 8.2);
        expect(filters.sort, 'rank');
        expect(filters.from, DateTime.utc(2024));
        expect(filters.until, DateTime.utc(2025));
        for (final escape in [false, true]) {
          await tester.tap(find.text('已筛选 · 页内排序'));
          await tester.pumpAndSettle();
          expect(find.text('2024'), findsOneWidget);
          await tester.enterText(fields.at(2), '2010');
          if (escape) {
            await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          } else {
            await tester.tap(find.text('取消'));
          }
          await tester.pumpAndSettle();
          expect(dialog, findsNothing);
          expect(requests, hasLength(1));
        }
        expect(tester.takeException(), isNull);
      },
    );
  }
}
