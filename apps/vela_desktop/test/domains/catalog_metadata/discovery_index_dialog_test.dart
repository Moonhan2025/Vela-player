import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_view.dart';

void main() {
  testWidgets(
    'empty keyword applies grouped filters and clearing text retires the pending search',
    (tester) async {
      final requests = <StreamDiscoveryPageRequest>[];
      final response = Completer<StreamDiscoveryPageResult>();
      await tester.binding.setSurfaceSize(const Size(1100, 860));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: VelaAppearanceScope(
            tokens: VelaVisualTokens.fromPreferences(
              const AppearancePreferences(reduceMotion: true),
            ),
            child: Scaffold(
              body: StreamDiscoveryView(
                initialSection: StreamDiscoverySection.search,
                onOpenSubject: (_) {},
                onManageSources: () {},
                loadSearch: (request) async {
                  requests.add(request);
                  if (request.query.isNotEmpty) return response.future;
                  return const StreamDiscoveryPageResult(
                    items: [BangumiSubjectCandidate(id: 10, name: 'Filtered', nameCn: '')],
                    status: StreamDiscoveryPageStatus.complete,
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('筛选'));
      await tester.pumpAndSettle();
      final fields = find.byType(TextFormField);
      await tester.enterText(fields.at(0), 'A、B；C');
      await tester.enterText(fields.at(1), 'TV');
      await tester.enterText(fields.at(2), '2024');
      await tester.enterText(fields.at(3), '8.5');
      await tester.tap(find.text('应用'));
      await tester.pumpAndSettle();
      final first = requests.single;
      expect(first.query, isEmpty);
      expect(first.filters!.tagGroups, [
        ['A', 'B'],
        ['C'],
      ]);
      expect(first.filters!.platform, 'TV');
      expect(first.filters!.from, DateTime.utc(2024));
      expect(first.filters!.until, DateTime.utc(2025));
      expect(first.filters!.minScore, 8.5);
      expect(find.text('Filtered'), findsOneWidget);
      final field = find.byKey(const ValueKey('stream-discovery-search-field'));
      await tester.enterText(field, '  Another  ');
      await tester.tap(find.byKey(const ValueKey('stream-discovery-search-submit')));
      await tester.pump();
      expect(requests.last.query, 'Another');
      var cancelled = false;
      requests.last.abortTrigger.then((_) => cancelled = true);
      await tester.enterText(field, '');
      await tester.pump();
      expect(cancelled, isTrue);
      response.complete(
        const StreamDiscoveryPageResult(
          items: [BangumiSubjectCandidate(id: 11, name: 'Obsolete', nameCn: '')],
          status: StreamDiscoveryPageStatus.complete,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Obsolete'), findsNothing);
      expect(requests, hasLength(2));
    },
  );
}
