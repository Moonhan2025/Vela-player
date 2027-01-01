import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/remote/auth/safe_redirect_guard.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_import.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/stream_source_health_store.dart';
import 'package:vela_desktop/src/media/stream_source_probe_pool.dart';

CompiledStreamRule _compileRule({
  required String name,
  required String host,
  bool useWebview = false,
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
    'useWebview': useWebview,
  };
  final entry = const StreamRuleImporter().importPayload(payload).entries.single;
  if (entry.disposition != StreamRuleImportDisposition.added ||
      entry.compiled == null) {
    throw StateError('Failed to compile test rule $name');
  }
  return entry.compiled!;
}

String _searchHtml(List<(String title, String href)> items) {
  final buffer = StringBuffer('<root>');
  for (final item in items) {
    buffer.write(
      "<li class='hit'><span class='name'>${item.$1}</span>"
      '<a href="${item.$2}">go</a></li>',
    );
  }
  buffer.write('</root>');
  return buffer.toString();
}

final class _ScriptedHttpClient implements StreamRuleHttpClient {
  _ScriptedHttpClient(this._handler);

  final Future<StreamRuleHttpResult> Function(
    StreamRuleTransportRequest request,
    StreamRequestCancellation cancellation,
  )
  _handler;

  @override
  Future<StreamRuleHttpResult> send(
    StreamRuleTransportRequest request, {
    required StreamRequestCancellation cancellation,
  }) => _handler(request, cancellation);
}

void main() {
  test(
    'health uses one verified DNS answer and never penalizes local blocks',
    () async {
      final history = StreamSourceHealthStore.shared;
      final before = history.checkpoint();
      for (final addresses in [
        ['198.18.0.1'],
        ['198.19.255.254'],
        ['127.0.0.1'],
        ['100.64.1.2'],
        ['10.1.1.1'],
        ['172.16.1.1'],
        ['192.168.0.1'],
        ['198.18.0.1', '10.0.0.1'],
      ]) {
        var lookups = 0;
        final pool = StreamSourceProbePool(
          addressPolicy: const StreamAddressPolicy.desktop(
            useSystemProxy: false,
          ),
          resolveHostForTesting: (_) async {
            lookups++;
            return addresses.map(InternetAddress.new).toList();
          },
        );
        final result = (await pool.checkHealth({
          'fixture': Uri.https('probe.example.invalid', '/'),
        }, cancellation: StreamRequestCancellation()))['fixture']!;
        expect(lookups, 1);
        expect(result.status, SourceHealth.restricted);
        final fake =
            addresses.length == 1 && addresses.first.startsWith('198.');
        expect(
          result.restriction,
          fake
              ? RestrictedAddressReason.fakeIpDns
              : RestrictedAddressReason.privateNetwork,
        );
        expect(result.reason, contains(fake ? '跟随系统代理' : '私网'));
        expect(result.reason, isNot(contains(addresses.first)));
      }
      expect(history.checkpoint(), before);
    },
  );

  group('StreamSourceProbePool', () {
    test('enforces maxConcurrency cap and streams per-rule updates', () async {
      final rules = List<CompiledStreamRule>.generate(
        8,
        (i) => _compileRule(name: 'Rule $i', host: 'r$i.example.test'),
      );
      var active = 0;
      var peak = 0;
      final client = _ScriptedHttpClient((request, cancellation) async {
        active++;
        if (active > peak) peak = active;
        await Future<void>.delayed(const Duration(milliseconds: 25));
        active--;
        final host = request.uri.host;
        if (host == 'r2.example.test' || host == 'r5.example.test') {
          return StreamRuleHttpResult.success(
            StreamRuleTransportResponse(
              statusCode: 200,
              bodyText: _searchHtml(<(String, String)>[
                ('Demo Work ($host)', '/detail/1'),
              ]),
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

      final pool = StreamSourceProbePool(
        maxConcurrency: 4,
        httpClient: client,
      );
      final updates = await pool
          .probeAll(
            rules: rules,
            keywords: const <String>['Demo Work', 'Demo'],
          )
          .toList();

      expect(peak, lessThanOrEqualTo(4));
      expect(peak, greaterThanOrEqualTo(2));

      final finalByRule = <String, StreamSourceProbeUpdate>{};
      for (final update in updates) {
        finalByRule[update.ruleId] = update;
      }
      expect(finalByRule.length, rules.length);
      final hits = finalByRule.values
          .where((u) => u.status == StreamSourceProbeStatus.hit)
          .toList();
      expect(hits, hasLength(2));
      for (final hit in hits) {
        expect(hit.items, hasLength(1));
        expect(hit.matchedKeyword, 'Demo Work');
      }
    });

    test('fails fast on 403/503 without WebView and retries single rule', () async {
      final rule = _compileRule(
        name: 'Blocked Site',
        host: 'blocked.example.test',
        useWebview: true,
      );
      var attempts = 0;
      final client = _ScriptedHttpClient((request, cancellation) async {
        attempts++;
        if (attempts == 1) {
          return StreamRuleHttpResult.success(
            StreamRuleTransportResponse(
              statusCode: 403,
              bodyText: '<html>Forbidden</html>',
              finalUri: request.uri,
            ),
          );
        }
        return StreamRuleHttpResult.success(
          StreamRuleTransportResponse(
            statusCode: 200,
            bodyText: _searchHtml(const <(String, String)>[
              ('Recovered Work', '/detail/42'),
            ]),
            finalUri: request.uri,
          ),
        );
      });

      final pool = StreamSourceProbePool(httpClient: client);
      final first = await pool.probeSingle(
        rule,
        keywords: const <String>['Recovered Work', 'Recovered'],
      );
      expect(first.status, StreamSourceProbeStatus.failed);
      expect(first.failureReason, '需要验证/被拦截');
      expect(attempts, 1);

      final retried = await pool.probeSingle(
        rule,
        keywords: const <String>['Recovered Work'],
      );
      expect(retried.status, StreamSourceProbeStatus.hit);
      expect(retried.items.single.name, 'Recovered Work');
    });

    test('cancels queued and in-flight requests cleanly on cancellation', () async {
      final rules = List<CompiledStreamRule>.generate(
        6,
        (i) => _compileRule(name: 'Slow $i', host: 'slow$i.example.test'),
      );
      var started = 0;
      var cancelledInFlight = 0;
      final firstStarted = Completer<void>();
      final client = _ScriptedHttpClient((request, cancellation) async {
        started++;
        if (!firstStarted.isCompleted) firstStarted.complete();
        final done = Completer<StreamRuleHttpResult>();
        unawaited(
          cancellation.whenCancelled.then((_) {
            cancelledInFlight++;
            if (!done.isCompleted) {
              done.complete(
                const StreamRuleHttpResult.failure(StreamFetchStatus.cancelled),
              );
            }
          }),
        );
        return done.future;
      });

      final cancellation = StreamRequestCancellation();
      final pool = StreamSourceProbePool(
        maxConcurrency: 2,
        httpClient: client,
      );
      final received = <StreamSourceProbeUpdate>[];
      final future = pool
          .probeAll(
            rules: rules,
            keywords: const <String>['Any'],
            cancellation: cancellation,
          )
          .forEach(received.add);

      await firstStarted.future;
      await Future<void>.delayed(const Duration(milliseconds: 10));
      cancellation.cancel();
      await future;

      expect(started, lessThanOrEqualTo(2));
      expect(cancelledInFlight, greaterThanOrEqualTo(1));
    });

    test('sorts hit -> probing -> empty -> failed while preserving priority', () {
      final list = <StreamSourceProbeUpdate>[
        StreamSourceProbeUpdate(
          ruleId: 'f1',
          ruleName: 'Failed 1',
          ruleVersion: '1',
          priorityIndex: 0,
          status: StreamSourceProbeStatus.failed,
          failureReason: '超时',
        ),
        StreamSourceProbeUpdate(
          ruleId: 'e1',
          ruleName: 'Empty 1',
          ruleVersion: '1',
          priorityIndex: 1,
          status: StreamSourceProbeStatus.empty,
        ),
        StreamSourceProbeUpdate(
          ruleId: 'p1',
          ruleName: 'Probing 1',
          ruleVersion: '1',
          priorityIndex: 2,
          status: StreamSourceProbeStatus.probing,
        ),
        StreamSourceProbeUpdate(
          ruleId: 'h2',
          ruleName: 'Hit 2',
          ruleVersion: '1',
          priorityIndex: 5,
          status: StreamSourceProbeStatus.hit,
          items: <StreamRuleSearchItem>[
            StreamRuleSearchItem(name: 'B', url: Uri.parse('/b')),
          ],
          matchedKeyword: 'B',
        ),
        StreamSourceProbeUpdate(
          ruleId: 'h1',
          ruleName: 'Hit 1',
          ruleVersion: '1',
          priorityIndex: 3,
          status: StreamSourceProbeStatus.hit,
          items: <StreamRuleSearchItem>[
            StreamRuleSearchItem(name: 'A', url: Uri.parse('/a')),
          ],
          matchedKeyword: 'A',
        ),
      ]..sort(compareStreamSourceProbeUpdates);

      expect(
        list.map((u) => u.ruleId).toList(),
        const <String>['h1', 'h2', 'p1', 'e1', 'f1'],
      );
    });
  });
}
