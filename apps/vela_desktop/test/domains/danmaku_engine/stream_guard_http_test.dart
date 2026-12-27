import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_models.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_transport.dart';

void main() {
  const ok = '{"comments":[{"p":"2,1,123","m":"ok"}]}';
  const budget = Duration(seconds: 5);
  const limit = 32 * 1024 * 1024;
  late HttpServer server;
  late DanmuServer endpoint;
  late DanmuApiTransport transport;
  late Future<HttpResponse> response;
  final directUrl =
      'https://${DanmakuDirectUrlPolicy.allowedHosts.first}/video/av42';

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final client = http.Client();
    addTearDown(client.close);
    transport = DanmuApiTransport(client);
    endpoint = (url: 'http://127.0.0.1:${server.port}', label: 'test');
    final first = Completer<HttpResponse>();
    server.listen((request) => first.complete(request.response));
    response = first.future;
  });

  Future<List<DanmakuComment>> fetch({
    Future<void>? cancelled,
    Duration timeout = budget,
  }) => transport.fetchCommentsOn(
    endpoint,
    42,
    cancelled: cancelled,
    sourceId: 's',
    timeout: timeout,
  );

  // Send only the specified wire bytes, without HttpResponse buffering the
  // tail of a chunk or completing a message on our behalf.
  Future<Socket> raw(String framing, {int status = 200}) async {
    final socket = await (await response).detachSocket(writeHeaders: false);
    addTearDown(socket.destroy);
    socket.write('HTTP/1.1 $status Test\r\n$framing\r\n\r\n');
    await socket.flush();
    return socket;
  }

  test('declared oversize fails without waiting for first body byte', () async {
    final check = expectLater(fetch(), throwsFormatException);
    await raw('Content-Length: ${limit + 1}');
    await check;
  });

  test('chunked response aborts immediately on actual byte overflow', () async {
    final check = expectLater(fetch(), throwsFormatException);
    final out = await raw('Transfer-Encoding: chunked');
    final block = Uint8List(65536)..fillRange(0, 65536, 32);
    for (var i = 0; i < limit ~/ block.length; i++) {
      out.write('10000\r\n');
      out.add(block);
      out.write('\r\n');
      if (i % 32 == 0) await out.flush();
    }
    out.write('1\r\nx\r\n');
    await out.flush();
    await check;
  });

  for (final overflow in [false, true]) {
    test('gzip applies limit to decoded bytes, overflow=$overflow', () async {
      final payload = gzip.encode(
        utf8.encode((overflow ? ' ' * limit : ' ') + ok),
      );
      final check = expectLater(
        fetch(),
        overflow
            ? throwsFormatException
            : completion(
                predicate<List<DanmakuComment>>(
                  (rows) => rows.single.text == 'ok',
                ),
              ),
      );
      final out = await response;
      out.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
      out.contentLength = payload.length;
      out.add(payload);
      await out.close();
      await check;
    });
  }

  test('oversized error preserves status, discards untrusted direct URL error body', () async {
    final check = expectLater(
      transport.fetchCommentsByDirectUrl(
        endpoint,
        directUrl,
        sourceId: 's',
        timeout: budget,
      ),
      throwsA(
        isA<DanmuDirectUrlRejectedException>()
            .having((e) => e.statusCode, 'status', 429)
            .having((e) => e.errorCode, 'safe code', 'http_429'),
      ),
    );
    final out = await raw('Transfer-Encoding: chunked', status: 429);
    final body = '{"errorCode":"private"}${' ' * 65536}';
    out.write('${body.length.toRadixString(16)}\r\n$body\r\n');
    await out.flush();
    await check;
  });

  test(
    'valid prefix is not published before EOF and invalid suffix is rejected',
    () async {
      var finished = false;
      final check = expectLater(
        fetch().whenComplete(() => finished = true),
        throwsFormatException,
      );
      final out = await response;
      out.write(ok);
      await out.flush();
      await Future<void>.delayed(const Duration(milliseconds: 25));
      expect(finished, isFalse);
      out.write('x');
      await out.close();
      await check;
    },
  );

  test('cancellation reaches loopback socket before server EOF', () async {
    final abort = Completer<void>();
    final check = expectLater(
      fetch(cancelled: abort.future),
      throwsA(isA<http.ClientException>()),
    );
    final socket = await raw('Content-Length: 512');
    socket.write(ok);
    await socket.flush();
    final disconnected = socket.drain<void>();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    abort.complete();
    await check;
    await disconnected.timeout(budget);
  });

  test('regular chunks do not renew the request deadline', () async {
    final check = expectLater(
      fetch(timeout: const Duration(milliseconds: 250)),
      throwsA(isA<TimeoutException>()),
    );
    final out = await response;
    out.bufferOutput = false;
    final timer = Timer.periodic(
      const Duration(milliseconds: 15),
      (_) => out.write(' '),
    );
    addTearDown(timer.cancel);
    await check.timeout(const Duration(seconds: 2));
  });
}
