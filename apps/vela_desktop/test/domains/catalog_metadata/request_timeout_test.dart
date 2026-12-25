import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_binding.dart';

http.Response _json(Object body, {int status = 200}) => http.Response.bytes(
  utf8.encode(jsonEncode(body)),
  status,
  headers: const <String, String>{'content-type': 'application/json'},
);

void main() {
  group('bangumi request timeout', () {
    test('Bangumi defaults to a 15s per-request limit', () {
      final client = HttpBangumiSearchClient();
      addTearDown(client.close);
      expect(client.timeout, const Duration(seconds: 15));
      expect(client.timeout, greaterThan(const Duration(seconds: 5)));
      expect(client.timeout, lessThanOrEqualTo(const Duration(seconds: 15)));
    });

    test('connectivity accepts a 6s response unless given a shorter timeout', () async {
      const items = '[{"id":1,"name":"Show"}]';
      final httpClient = MockClient((request) async {
        await Future<void>.delayed(const Duration(seconds: 6));
        if (request.url.path == '/v0/episodes') {
          return http.Response('{"total":1,"data":[{"id":1,"subject_id":12,"type":0,"sort":1,"name":"Show"}]}', 200);
        }
        if (request.url.path == '/p1/subjects/12/episodes') {
          return http.Response('{"total":1,"data":[{"id":1,"subjectID":12,"type":0,"sort":1,"name":"Show","nameCN":""}]}', 200);
        }
        return http.Response(request.method == 'POST'
            ? '{"total":1,"data":$items}'
            : '[{"weekday":{"id":1},"items":$items}]', 200);
      });
      addTearDown(httpClient.close);
      const limit = Duration(milliseconds: 50);
      final client = HttpBangumiSearchClient(client: httpClient);
      final fast = HttpBangumiSearchClient(client: httpClient, timeout: limit);
      final normal = client.testConnectivity();
      for (final short in await Future.wait([
        client.testConnectivity(timeout: limit),
        fast.testConnectivity(),
      ])) {
        expect(short.ok, isFalse);
        expect(short.errorMessage, contains('超时'));
      }
      expect((await normal).ok, isTrue);
    });
  });

  group('bangumi diagnostics', () {
    test('B6-C09 detail distinguishes timeout, offline and real HTTP status', () async {
      for (final message in ['Bangumi 服务响应超时', '网络不可用', 'HTTP 503']) {
        final store = BangumiDiscoveryStore(
          client: HttpBangumiSearchClient(
            client: MockClient((r) async {
              if (message.contains('超时')) throw TimeoutException('slow');
              if (message.contains('网络')) throw const SocketException('dns');
              return http.Response('', 503);
            }),
          ),
        );
        final model = await loadStreamWorkDetail(
          store: store,
          subject: const BangumiSubjectCandidate(id: 12, name: 'Show', nameCn: ''),
        );
        expect(model.failureMessage, contains(message));
      }
    });
    test('B6-C10 probe partial outage preserves timeout and timing', () async {
      final urls = <Uri>[];
      final client = HttpBangumiSearchClient(
        client: MockClient((r) async {
          urls.add(r.url);
          if (r.url.path.endsWith('/episodes')) throw TimeoutException('slow');
          final items = [
            {'id': 1, 'name': 'a', 'type': 2},
          ];
          return _json(
            r.method == 'GET'
                ? [
                    {
                      'weekday': {'id': 1},
                      'items': items,
                    },
                  ]
                : {'total': 1, 'data': items},
          );
        }),
      );
      final report = await client.testConnectivity();
      expect(urls.where((e) => e.path == '/v0/episodes').single.query, 'subject_id=12&limit=1&offset=0');
      expect(urls.where((e) => e.path == '/p1/subjects/12/episodes').single.query, 'limit=1&offset=0');
      expect(report.errorMessage, contains('部分接口异常'));
      expect(report.statusCode, isNull);
      expect(report.details[2], matches('分集接口.*超时.*ms'));
      expect(report.details[4], matches('分集接口\\(next\\).*超时.*ms'));
      expect((await client.fetchEpisodeCatalog(12)).issue?.name, 'timeout');
    });
  });
}
