import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/app/stream_directory_discovery.dart' show streamRuleWorkId;
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_import.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/stream_source_probe_pool.dart';
import 'package:vela_desktop/src/quality/network_settings.dart';
import 'package:vela_desktop/src/ui/workspace/work_source_probe_sheet.dart';

CompiledStreamRule _compileRule({required String name, required String host}) {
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
  test('B7-H04 stable identities isolate rule, work and season while dropping query tokens', () {
    final a = _compileRule(name: 'RuleA', host: 'a.example.test');
    final b = _compileRule(name: 'RuleB', host: 'b.example.test');
    StreamRuleSearchItem item(String path, String token) =>
        StreamRuleSearchItem(name: 'Show', url: Uri.https('a.example.test', path, {'token': token}));
    final key = streamRuleWorkId(a, item('/work/1', 'x'), 1);
    expect(key, streamRuleWorkId(a, item('/work/1', 'y'), 1));
    expect(key, isNot(streamRuleWorkId(a, item('/work/2', 'x'), 1)));
    expect(key, isNot(streamRuleWorkId(a, item('/work/1', 'x'), 2)));
    expect(key, isNot(streamRuleWorkId(b, item('/work/1', 'x'), 1)));
  });
  testWidgets('B7-P03/P04 slow request times out at 12s, first hit is immediate', (tester) async {
    final pending = Completer<StreamRuleHttpResult>();
    final client = _MockProbeClient((r) async {
      if (r.uri.host.startsWith('slow')) return pending.future;
      return StreamRuleHttpResult.success(
        StreamRuleTransportResponse(
          statusCode: 200,
          bodyText: "<root><li class='hit'><span class='name'>Show</span><a href='/a'>go</a></li></root>",
          finalUri: r.uri,
        ),
      );
    });
    final updates = <StreamSourceProbeUpdate>[];
    final done = StreamSourceProbePool(httpClient: client)
        .probeAll(
          rules: [
            for (final name in ['slow', 'fast']) _compileRule(name: name, host: '$name.example.test'),
          ],
          keywords: const ['Show'],
        )
        .where((e) => e.status != StreamSourceProbeStatus.probing)
        .forEach(updates.add);
    await tester.pump();
    expect(updates.single.status, StreamSourceProbeStatus.hit);
    await tester.pump(const Duration(milliseconds: 11999));
    expect(updates, hasLength(1));
    await tester.pump(const Duration(milliseconds: 1));
    expect(updates.last.status, StreamSourceProbeStatus.failed);
    await done;
  });

  for (final cap in [2, 4, 6]) {
    testWidgets('B7-P01 observed concurrency $cap and slow hit after six seconds', (tester) async {
      var active = 0;
      var peak = 0;
      final client = _MockProbeClient((r) async {
        active++;
        if (active > peak) peak = active;
        await Future<void>.delayed(const Duration(seconds: 7));
        active--;
        return StreamRuleHttpResult.success(
          StreamRuleTransportResponse(
            statusCode: 200,
            bodyText: "<root><li class='hit'><span class='name'>Show</span><a href='/a'>go</a></li></root>",
            finalUri: r.uri,
          ),
        );
      });
      final pool = cap == 6
          ? StreamSourceProbePool(httpClient: client)
          : StreamSourceProbePool(maxConcurrency: cap, httpClient: client);
      final stream = pool.probeAll(
        rules: [for (var i = 0; i < 8; i++) _compileRule(name: 'Rule$i', host: 'r$i.example.test')],
        keywords: const ['Show'],
      );
      final hits = <StreamSourceProbeUpdate>[];
      final done = stream.where((r) => r.status == StreamSourceProbeStatus.hit).forEach(hits.add);
      await tester.pump();
      expect(peak, cap);
      await tester.pump(const Duration(seconds: 6));
      expect(hits, isEmpty);
      await tester.pump(const Duration(seconds: 1));
      expect(hits.length, cap);
      await tester.pump(const Duration(seconds: 28));
      await done;
      expect(peak, cap);
      expect(hits.length, 8);
    });
  }

  test('B7-P01 defaults', () {
    expect(StreamSourceProbePool.defaultMaxConcurrency, 6);
    expect(StreamSourceProbePool.defaultRequestTimeout, const Duration(seconds: 12));
  });
  testWidgets('B7-P07 route toggle restarts once', (tester) async {
    final old = VelaNetworkSettingsStore.instance;
    addTearDown(() => VelaNetworkSettingsStore.instance = old);
    final store = VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(persistToDisk: false);
    final client = _MockProbeClient(
      (r) async => StreamRuleHttpResult.success(
        StreamRuleTransportResponse(
          statusCode: 200,
          bodyText: "<li class='hit'><span class='name'>Show</span><a href='/a'>a</a></li>",
          finalUri: r.uri,
        ),
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WorkSourceProbeSheet(
            workTitle: 'Show',
            rules: [_compileRule(name: 'Test', host: 'abc.example.test')],
            keywords: const ['Show'],
            probePool: StreamSourceProbePool(httpClient: client),
            onPlayItem: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final initial = client.callCount;
    expect(find.textContaining('系统代理'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('probe-route-toggle')));
    await tester.pumpAndSettle();
    expect(store.value.streamRuleProxyMode, StreamRuleProxyMode.direct);
    expect(client.callCount, initial * 2);
    await store.update(store.value.copyWith(streamRuleProxyMode: StreamRuleProxyMode.followGlobal));
    await tester.pumpAndSettle();
    expect(client.callCount, initial * 3);
  });
}
