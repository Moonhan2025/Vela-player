import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/danmaku_parser.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_transport.dart';

const _endpoint = (url: 'http://localhost', label: 'test');
const _timeout = Duration(seconds: 5);

String _sample(int count) => jsonEncode({
  'comments': [
    null,
    {'m': 'broken'},
    for (var i = 0; i < count; i++)
      {
        'p': '${count - i}.76,${1 + i % 5},${i * 9}',
        'shift': -0.25,
        'm': ' 弹幕 #$i 🎞️ ',
        'cid': i,
      },
  ],
});

Object _fields(DanmakuComment item) => (
  item.id,
  item.sourceId,
  item.timestamp,
  item.text,
  item.mode,
  item.colorArgb,
  item.fontSize,
  item.isSelf,
);

void main() {
  final directUrl =
      'https://${DanmakuDirectUrlPolicy.allowedHosts.first}/video/av42';
  for (final size in [1000, 5000, 20000, 50000]) {
    test('online JSON $size comments preserve all mapped fields', () async {
      final text = _sample(size);
      final bytes = utf8.encode(text);
      final expected = DanmakuParser.parseJson(text, sourceId: 's');
      final client = MockClient((_) async => http.Response.bytes(bytes, 200));
      addTearDown(client.close);
      final transport = DanmuApiTransport(client);
      final result = size == 20000
          ? await transport.fetchCommentsByDirectUrl(
              _endpoint,
              directUrl,
              sourceId: 's',
              timeout: _timeout,
            )
          : await transport.fetchCommentsOn(
              _endpoint,
              5,
              sourceId: 's',
              timeout: _timeout,
            );
      expect(result, hasLength(size));
      for (var i = 0; i < size; i++) {
        if (_fields(result[i]) != _fields(expected[i])) {
          fail('comment $i differs for ${bytes.length} bytes');
        }
      }
    });
  }

  for (final shape in [
    '[{"c":"1.25,16777215,4,20","m":"array"}]',
    '{"danmuku":[[2,"top",256,"","variant"]]}',
  ]) {
    test('alternate JSON shape $shape in a large response', () async {
      final text = '${' ' * 32768}$shape';
      final client = MockClient(
        (_) async => http.Response.bytes(utf8.encode(text), 200),
      );
      addTearDown(client.close);
      final rows = await DanmuApiTransport(client)
          .fetchCommentsOn(_endpoint, 42, sourceId: 's', timeout: _timeout);
      expect(
        _fields(rows.single),
        _fields(DanmakuParser.parseJson(text, sourceId: 's').single),
      );
    });
  }

  for (final direct in [true, false]) {
    test(
      'cancel after EOF while parsing rejects stale 50k results, direct=$direct',
      () async {
        final cancelled = Completer<void>();
        final bytes = utf8.encode(_sample(50000));
        final client = MockClient.streaming((_, _) async {
          final body = Stream<List<int>>.value(bytes).transform(
            StreamTransformer<List<int>, List<int>>.fromHandlers(
              handleDone: (sink) {
                sink.close();
                Timer.run(cancelled.complete);
              },
            ),
          );
          return http.StreamedResponse(body, 200);
        });
        addTearDown(client.close);
        final transport = DanmuApiTransport(client);
        final request = direct
            ? transport.fetchCommentsByDirectUrl(
                _endpoint,
                directUrl,
                sourceId: 'old',
                timeout: _timeout,
                cancelled: cancelled.future,
              )
            : transport.fetchCommentsOn(
                _endpoint,
                10,
                sourceId: 'old',
                timeout: _timeout,
                cancelled: cancelled.future,
              );
        await expectLater(
          request,
          throwsA(isA<http.RequestAbortedException>()),
        );
      },
    );
  }

  for (final before in [true, false]) {
    test(
      'episode ownership lost ${before ? 'before' : 'during'} decode',
      () async {
        var revision = 1;
        final bytes = utf8.encode(before ? '{invalid' : _sample(20000));
        final client = MockClient((_) async {
          if (before) {
            revision++;
          } else {
            Timer.run(() => revision++);
          }
          return http.Response.bytes(bytes, 200);
        });
        addTearDown(client.close);
        final request = DanmuApiTransport(client).fetchCommentsOn(
          _endpoint,
          7,
          sourceId: 'old',
          timeout: _timeout,
          isCurrent: () => revision == 1,
        );
        await expectLater(
          request,
          throwsA(isA<http.RequestAbortedException>()),
        );
      },
    );
  }
}
