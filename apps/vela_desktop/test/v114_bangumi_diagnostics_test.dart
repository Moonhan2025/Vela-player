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
    expect(urls.where((e) => e.path.endsWith('/episodes')).single.query, 'subject_id=12&limit=1&offset=0');
    expect(report.errorMessage, contains('部分接口异常'));
    expect(report.statusCode, isNull);
    expect(report.details[2], matches('分集接口.*超时.*ms'));
    expect((await client.fetchEpisodeCatalog(12)).issue?.name, 'timeout');
  });
}
