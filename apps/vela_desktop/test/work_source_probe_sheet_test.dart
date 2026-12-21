// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_import.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/stream_source_probe_pool.dart';
import 'package:vela_desktop/src/ui/workspace/work_source_probe_sheet.dart';

CompiledStreamRule _compileRule({
  required String name,
  required String host,
}) {
  final payload = <String, Object?>{
    'name': name,
    'version': '1',
    'enabled': true,
    'baseUrl': 'https://$host',
    'searchMode': 'xpath',
    'searchURL': '/search?q=@keyword',
    'searchList': "//li[@class='hit']",
    'searchName': ".//span[@class='name']/text()",
    'searchResult': './/a/@href',
    'chapterMode': 'xpath',
    'chapterRoads': "//div[@class='road']",
    'chapterResult': './a',
  };
  return const StreamRuleImporter().importPayload(payload).entries.single.compiled!;
}

final class _MockProbeClient implements StreamRuleHttpClient {
  _MockProbeClient(this._handler);

  final Future<StreamRuleHttpResult> Function(StreamRuleTransportRequest) _handler;
  int callCount = 0;

  @override
  Future<StreamRuleHttpResult> send(
    StreamRuleTransportRequest request, {
    required StreamRequestCancellation cancellation,
  }) {
    callCount++;
    return _handler(request);
  }
}

void main() {
  testWidgets(
    'WorkSourceProbeSheet sorts live hits to top, expands items, and emits direct play selection',
    (WidgetTester tester) async {
      final failedRule = _compileRule(name: '7sefun', host: 's1.example.test');
      final hitRuleA = _compileRule(name: 'giriGiriLove', host: 's2.example.test');
      final hitRuleB = _compileRule(name: 'DM84', host: 's3.example.test');

      final client = _MockProbeClient((request) async {
        switch (request.uri.host) {
          case 's1.example.test':
            return StreamRuleHttpResult.success(
              StreamRuleTransportResponse(
                statusCode: 403,
                bodyText: 'Forbidden',
                finalUri: request.uri,
              ),
            );
          case 's2.example.test':
            return StreamRuleHttpResult.success(
              StreamRuleTransportResponse(
                statusCode: 200,
                bodyText:
                    "<root><li class='hit'><span class='name'>Frieren S2</span>"
                    '<a href="/d/1">go</a></li>'
                    "<li class='hit'><span class='name'>Frieren OVA</span>"
                    '<a href="/d/2">go</a></li></root>',
                finalUri: request.uri,
              ),
            );
          default:
            return StreamRuleHttpResult.success(
              StreamRuleTransportResponse(
                statusCode: 200,
                bodyText:
                    "<root><li class='hit'><span class='name'>Frieren DM84</span>"
                    '<a href="/d/9">go</a></li></root>',
                finalUri: request.uri,
              ),
            );
        }
      });

      final pool = StreamSourceProbePool(httpClient: client);
      WorkSourceProbePlaySelection? played;

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () {
                  showDialog<void>(
                    context: context,
                    builder: (_) => WorkSourceProbeSheet(
                      workTitle: 'Frieren',
                      rules: <CompiledStreamRule>[failedRule, hitRuleA, hitRuleB],
                      keywords: const <String>['Frieren'],
                      probePool: pool,
                      onPlayItem: (selection) => played = selection,
                    ),
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      // Subtitle reflects total sources & total results.
      expect(find.text('3 个来源 · 1 个结果'), findsOneWidget);

      // Hit rules sort above failed rule.
      final hitAY = tester
          .getTopLeft(find.byKey(ValueKey<String>('work-source-probe-row-${hitRuleA.document.id}')))
          .dy;
      final failedY = tester
          .getTopLeft(find.byKey(ValueKey<String>('work-source-probe-row-${failedRule.document.id}')))
          .dy;
      expect(hitAY, lessThan(failedY));

      // The relevant source expands first. Rejected works remain manually accessible.
      expect(find.text('Frieren S2'), findsNothing);
      expect(find.text('Frieren DM84'), findsOneWidget);
      await tester.tap(
        find.byKey(
          ValueKey<String>('work-source-probe-header-${hitRuleA.document.id}'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Frieren DM84'), findsOneWidget);

      expect(find.text('Frieren S2'), findsOneWidget);
      // Tapping play button on second item of hitRuleA closes dialog and emits locked selection.
      await tester.tap(
        find.byKey(ValueKey<String>('work-source-probe-play-${hitRuleA.document.id}-1')),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey<String>('work-source-probe-sheet')), findsNothing);
      expect(played, isNotNull);
      expect(played!.ruleId, hitRuleA.document.id);
      expect(played!.keyword, 'Frieren');
      expect(played!.workIndex, 1);
      expect(played!.item.name, 'Frieren OVA');
    },
  );

  testWidgets(
    'WorkSourceProbeSheet top manual search input re-probes all rules with edited keyword',
    (WidgetTester tester) async {
      final rule = _compileRule(name: 'DM84', host: 'manual.example.test');
      final probedQueries = <String>[];
      final client = _MockProbeClient((request) async {
        final q = request.uri.queryParameters['q'] ?? '';
        probedQueries.add(q);
        if (q == '芙莉莲') {
          return StreamRuleHttpResult.success(
            StreamRuleTransportResponse(
              statusCode: 200,
              bodyText:
                  "<root><li class='hit'><span class='name'>葬送的芙莉莲 第二季</span>"
                  '<a href="/d/20">go</a></li></root>',
              finalUri: request.uri,
            ),
          );
        }
        return StreamRuleHttpResult.success(
          StreamRuleTransportResponse(
            statusCode: 200,
            bodyText: '<root></root>',
            finalUri: request.uri,
          ),
        );
      });

      final pool = StreamSourceProbePool(httpClient: client);
      WorkSourceProbePlaySelection? played;

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () {
                  showDialog<void>(
                    context: context,
                    builder: (_) => WorkSourceProbeSheet(
                      workTitle: '葬送的芙莉莲 第2季',
                      rules: <CompiledStreamRule>[rule],
                      keywords: const <String>['葬送的芙莉莲 第2季'],
                      probePool: pool,
                      onPlayItem: (selection) => played = selection,
                    ),
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      final inputFinder = find.byKey(
        const ValueKey<String>('work-source-probe-search-input'),
      );
      expect(inputFinder, findsOneWidget);
      expect(
        tester.widget<TextField>(inputFinder).controller?.text,
        '葬送的芙莉莲 第2季',
      );
      expect(find.text('1 个来源 · 0 个结果'), findsOneWidget);

      await tester.enterText(inputFinder, '芙莉莲');
      await tester.tap(
        find.byKey(const ValueKey<String>('work-source-probe-search-submit')),
      );
      await tester.pumpAndSettle();

      expect(probedQueries, contains('芙莉莲'));
      expect(find.text('1 个来源 · 1 个结果'), findsOneWidget);
      expect(find.text('葬送的芙莉莲 第二季'), findsOneWidget);

      await tester.tap(
        find.byKey(ValueKey<String>('work-source-probe-play-${rule.document.id}-0')),
      );
      await tester.pumpAndSettle();

      expect(played, isNotNull);
      expect(played!.keyword, '芙莉莲');
      expect(played!.item.name, '葬送的芙莉莲 第二季');
    },
  );
}
