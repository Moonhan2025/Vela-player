import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_transport.dart';

const _mime = 'application/vnd.vela.search+ndjson';
const _id = 'vl1.renren.123.receipt';
const _server = (url: 'http://127.0.0.1:9321', label: '');

Map<String, Object> _row(Object id, [Object? source]) => {
  'animeId': 101,
  'bangumiId': id,
  'animeTitle': 'Orbit',
  'source': ?source,
};

String _document(List<Object> rows, [String? kind]) =>
    jsonEncode({'kind': ?kind, 'success': true, 'animes': rows});

void main() {
  for (final mode in ['batch', 'final', 'cache', 'external', 'automatic']) {
    test('catalog source ownership on $mode', () async {
      final managed = mode != 'external' && mode != 'automatic';
      final stream = mode == 'batch' || mode == 'final';
      final good = _row(_id, 'renren');
      final invalid = [
        _row(_id, 'bilibili'),
        _row('vl1.renren.2.token'),
        _row('vl1.renren.3.token', 'Renren'),
        _row('vl1.renren.4.token', 7),
        _row('vl1.renren..token', 'renren'),
        _row('vl1.renren.5.', 'renren'),
        _row('vl1.renren.6.token.extra', 'renren'),
      ];
      final mixed = [...invalid, good, _row(42), _row('legacy.A')];
      final body = stream
          ? [
              if (mode == 'batch') ...[
                _document(invalid, 'batch'),
                _document([good], 'batch'),
              ],
              _document(mixed, 'final'),
              '',
            ].join('\n')
          : _document(mixed);
      final client = MockClient((request) async {
        expect(request.headers['accept'], managed ? _mime : 'application/json');
        return http.Response(
          body,
          200,
          headers: {'content-type': stream ? _mime : 'application/json'},
        );
      });
      addTearDown(client.close);
      final api = DanmuApiTransport(
        client,
        managedPrimary: (_) => mode != 'external',
      );
      final early = <String>[];
      final rows = await api.searchAnimeOn(
        _server,
        'Orbit',
        timeout: const Duration(seconds: 2),
        manual: mode != 'automatic',
        onBatch: (hits) => early.addAll(hits.map((h) => h.source)),
      );
      expect(early, mode == 'batch' ? ['renren'] : isEmpty);
      expect(
        rows.map((r) => r.bangumiId),
        managed
            ? [_id, '42', 'legacy.A']
            : mixed.map((r) => r['bangumiId'].toString()),
      );
      expect(rows.first.source, managed ? 'renren' : 'bilibili');
    });
  }
}
