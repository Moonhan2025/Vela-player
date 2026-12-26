import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import 'memory_socket.dart';

final class ManualClock {
  final _alarms = <void Function()>{};
  void Function() schedule(Duration limit, void Function() fire) {
    _alarms.add(fire);
    return () => _alarms.remove(fire);
  }

  int get pending => _alarms.length;
}

enum Fault {
  ok,
  down,
  dns,
  tls,
  slow,
  html,
  envelope,
  wrongKey,
  wrongId,
  blank,
  wrongType,
  malformed,
  cut,
  episodes,
  redirect,
  badMime,
  partialBody,
}

/// Route the production abortable request to a private TCP listener. Only
/// resolver and TLS failures are injected before HTTP. The memory transport
/// is opt-in for fixture tests, never an automatic fallback.
final class Loopback extends http.BaseClient {
  Loopback._(this._server, this._memory) {
    final io = HttpClient()..findProxy = (_) => 'DIRECT';
    if (_memory != null) io.connectionFactory = _memory.connect;
    _client = IOClient(io);
    _server.listen(_respond);
  }

  final HttpServer _server;
  final MemoryListener? _memory;
  late final IOClient _client;
  final faults = <Fault>[];
  final requests = <Uri>[];
  final received = <Fault>[];
  final waiting = Completer<void>();
  final release = Completer<void>();
  final cancelled = Completer<void>();
  final readingBody = Completer<void>();

  static Future<Loopback> start({bool memory = false}) async {
    if (memory) {
      final listener = MemoryListener();
      return Loopback._(HttpServer.listenOn(listener), listener);
    }
    return Loopback._(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
      null,
    );
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request is! http.AbortableRequest ||
        request.abortTrigger == null ||
        request.followRedirects ||
        request.method != 'GET') {
      throw StateError('Expected single abortable GET');
    }
    requests.add(request.url);
    final fault = faults.removeAt(0);
    if (fault == Fault.dns) throw const SocketException('Failed host lookup');
    if (fault == Fault.tls) throw const HandshakeException('TLS handshake');
    final uri = Uri(
      scheme: 'http',
      host: _server.address.address,
      port: _server.port,
      path: '/${fault.name}',
    );
    final redirected =
        http.AbortableRequest('GET', uri, abortTrigger: request.abortTrigger)
          ..followRedirects = false
          ..headers.addAll(request.headers);
    try {
      final response = await _client.send(redirected);
      if (fault != Fault.partialBody) return response;
      Stream<List<int>> observe() async* {
        try {
          await for (final bytes in response.stream) {
            if (!readingBody.isCompleted) readingBody.complete();
            yield bytes;
          }
        } on http.RequestAbortedException {
          if (!cancelled.isCompleted) cancelled.complete();
          rethrow;
        }
      }

      return http.StreamedResponse(
        observe(),
        response.statusCode,
        headers: response.headers,
      );
    } on http.RequestAbortedException {
      if (!cancelled.isCompleted) cancelled.complete();
      rethrow;
    }
  }

  Future<void> _respond(HttpRequest request) async {
    final fault = Fault.values.byName(request.uri.pathSegments.single);
    received.add(fault);
    final response = request.response;
    response.headers.contentType = ContentType.json;
    final body = <String, Object>{
      'id': 12,
      'type': 2,
      'name': 'Updated',
      'summary': 'New detail',
      if (fault == Fault.slow) ...{
        'progress': 0,
        'completed': false,
        'bangumiSubjectId': 998,
        'preference': {'danmakuEnabled': true, 'audioLanguage': 'en'},
      },
      'images': {'large': 'https://127.0.0.1/cover'},
    };
    if (fault == Fault.slow ||
        fault == Fault.cut ||
        fault == Fault.partialBody) {
      if (fault == Fault.partialBody) {
        response.bufferOutput = false;
        response.write('{"id":12,');
        await response.flush();
      }
      if (!waiting.isCompleted) waiting.complete();
      await release.future;
      if (fault == Fault.cut) {
        (await response.detachSocket(writeHeaders: false)).destroy();
        return;
      }
    }
    switch (fault) {
      case Fault.down:
        response.statusCode = 503;
      case Fault.redirect:
        response.statusCode = 302;
        response.headers.set(HttpHeaders.locationHeader, '/ok');
      case Fault.html:
        response.write('<html>Login</html>');
      case Fault.badMime:
        response.headers.contentType = ContentType.html;
      case Fault.envelope:
        body.addAll({'code': 404, 'error': 'Not found'});
      case Fault.wrongKey:
        body['key'] = 'bangumi:13';
      case Fault.wrongId:
        body['id'] = 13;
      case Fault.blank:
        body['name'] = ' ';
      case Fault.wrongType:
        body['type'] = 1;
      case Fault.malformed:
        body['summary'] = <String>[];
      case Fault.episodes:
        body.clear();
        body.addAll({
          'total': 1,
          'data': [
            {
              'subjectID': 12,
              'subject_id': 12,
              'id': 99,
              'sort': 1,
              'type': 0,
              'name': 'Opening',
            },
          ],
        });
      default:
        break;
    }
    if (fault != Fault.html) response.write(jsonEncode(body));
    await response.close();
  }

  Future<void> shutdown() async {
    if (!release.isCompleted) release.complete();
    _client.close();
    await _server.close(force: true);
    await _memory?.close();
  }
}
