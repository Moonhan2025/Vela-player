// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_view.dart';

void main() {
  for (final theme in VelaSurfaceTheme.values) {
    testWidgets(
      'discovery submit contrast, sizing and single dispatch $theme',
      (tester) async {
        final t = VelaVisualTokens.fromPreferences(
          AppearancePreferences(surfaceTheme: theme, reduceMotion: true),
        );
        final submitted = <String>[];
        await tester.binding.setSurfaceSize(const Size(480, 780));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.pumpWidget(
          MaterialApp(
            home: VelaAppearanceScope(
              tokens: t,
              child: MediaQuery(
                data: MediaQueryData(textScaler: TextScaler.linear(1.4)),
                child: Scaffold(
                  body: StreamDiscoveryView(
                    initialSection: StreamDiscoverySection.search,
                    onOpenSubject: (_) {},
                    onManageSources: () {},
                    onBack: () {},
                    loadSearch: (request) async {
                      submitted.add(request.query);
                      return StreamDiscoveryPageResult(
                        items: const [],
                        status: StreamDiscoveryPageStatus.complete,
                        hasMore: false,
                        stale: false,
                        offline: false,
                        calendarDays: const [],
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final button = find.byKey(
          const ValueKey('stream-discovery-search-submit'),
        );
        final style = tester.widget<FilledButton>(button).style!;
        expect(
          style.backgroundColor!.resolve({WidgetState.hovered}),
          t.actionAccentColor,
        );
        expect(
          style.foregroundColor!.resolve({WidgetState.focused}),
          t.onActionAccentColor,
        );
        expect(style.animationDuration, Duration.zero);
        await tester.enterText(
          find.byKey(const ValueKey('stream-discovery-search-field')),
          '雪',
        );
        await tester.ensureVisible(button);
        await tester.pumpAndSettle();
        await tester.tap(button);
        await tester.pumpAndSettle();
        expect(submitted, ['雪']);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
