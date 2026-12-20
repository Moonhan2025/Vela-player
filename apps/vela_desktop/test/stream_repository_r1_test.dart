import 'dart:io';

import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_source_probe_pool.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/stream_repository_index.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';

StreamRuleCompileResult compile(Map<String, Object?> changes) =>
    streamRuleCompiler.compile(
      StreamRuleDocument(
        id: 'test',
        version: '1',
        name: 'test',
        enabled: true,
        payload: {
          'baseURL': 'https://media.example.invalid/',
          'searchUrl': '/search?q=@keyword',
          'search_list': '//li',
          'SEARCHNAME': './/a/text()',
          'searchResult': './/a/@href',
          'chapterRoads': '//section',
          'chapterResult': './/a',
          ...changes,
        },
      ),
    );

void main() {
  test('legacy optional flags default safely, ambiguous input fails', () {
    for (final value in ['', 'FALSE', 0]) {
      final result = compile({'usePost': value});
      expect(
        result.compiled?.stages[StreamRuleStageKind.search]?.method,
        'GET',
      );
    }
    expect(
      compile({
        'usePost': {'x': 1},
      }).diagnostics.first.userMessage,
      contains('搜索提交方式'),
    );
    expect(compile({'searchMode': 42}).compiled, isNull);
  });

  test('slow success carries elapsed time', () async {
    final result = await const StreamSourceProbePool().checkHealth(
      {'slow': Uri.parse('https://media.example.invalid/')},
      cancellation: StreamRequestCancellation(),
      requestForTesting: (_, token) async {
        await Future<void>.delayed(const Duration(milliseconds: 1550));
        return 200;
      },
    );
    expect(result['slow']!.status, SourceHealth.slow);
    expect(result['slow']!.elapsedMs, greaterThanOrEqualTo(1500));
  });
  test('mixed DNS answers reject before connection', () async {
    const host = 'rules.example.invalid';
    final t = StreamTransport(
      allowedHosts: {host},
      resolveHostForTesting: (_) async => [
        InternetAddress('2606:4700::1111'),
        InternetAddress('fdfe:dcba:9876::1'),
      ],
    );
    addTearDown(t.close);
    final response = await t.getNoRedirect(Uri.https(host, '/index.json'));
    expect(response.status, StreamFetchStatus.blockedAddress);
  });

  test(
    'bounded timeout leaves next source usable and restricted sites protected',
    () async {
      const pool = StreamSourceProbePool(
        maxConcurrency: 2,
        requestTimeout: Duration(milliseconds: 40),
      );
      final uri = Uri.parse('https://media.example.invalid/');
      var active = 0, peak = 0;
      final cancel = StreamRequestCancellation();
      final result = await pool.checkHealth(
        {
          for (final k in ['hang', '403', '200', '404']) k: uri.resolve(k),
        },
        cancellation: cancel,
        requestForTesting: (url, token) async {
          active++;
          if (active > peak) peak = active;
          try {
            if (url.path == '/hang') await token.whenCancelled;
            await Future<void>.delayed(const Duration(milliseconds: 1));
            return int.parse(url.pathSegments.last);
          } finally {
            active--;
          }
        },
      );
      expect(peak, 2);
      expect(result['hang']!.reason, contains('超时'));
      expect(result['403']!.status, SourceHealth.restricted);
      expect(result['200']!.status, SourceHealth.available);
      expect(result['404']!.status, SourceHealth.dead);
    },
  );
  test('cancel discards inflight and queued health checks', () async {
    final cancel = StreamRequestCancellation();
    final uri = Uri.parse('https://media.example.invalid/');
    var calls = 0;
    final result = const StreamSourceProbePool(maxConcurrency: 1).checkHealth(
      {'a': uri, 'b': uri},
      cancellation: cancel,
      requestForTesting: (_, token) async {
        calls++;
        await token.whenCancelled;
        return 200;
      },
    );
    cancel.cancel();
    expect(await result, isEmpty);
    expect(calls, 1);
  });

  for (final host in [
    'localhost.',
    '127.1.2.3',
    '10.1.1.1',
    '172.31.0.1',
    '192.168.1.1',
    '169.254.1.2',
    '[::1]',
    '[fc00::1]',
    '[fe80::1]',
    '[::ffff:10.0.0.1]',
    '2130706433',
  ]) {
    test(
      'reject $host',
      () => expect(
        () => StreamRepositoryLocation.parse('https://$host/index.json'),
        throwsA(isA<StreamRepositoryException>()),
      ),
    );
  }
  test('aliases and defaults', () => expect(compile({}).compiled, isNotNull));
  test('missing fields and unsafe features', () {
    expect(
      compile({'searchResult': null}).diagnostics.first.message,
      contains('详情'),
    );
    expect(
      compile({'customScript': 'x'}).diagnostics.first.message,
      contains('脚本'),
    );
    expect(
      compile({'searchUrl': 'ftp://media.example.invalid/'})
          .diagnostics
          .first
          .message,
      contains('HTTPS'),
    );
  });
}
