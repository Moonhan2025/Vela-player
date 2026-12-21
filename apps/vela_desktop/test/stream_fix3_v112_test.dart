import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:vela_desktop/src/media/remote/auth/stream_media_lease.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_cdn_header_policy_cache.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_range_lease.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';

const loopbackPolicy = StreamAddressPolicy.isolatedLoopbackForTesting(allowInsecureHttp: true);

const mp4 = <int>[
  0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, // 'ftyp'
  0x69, 0x73, 0x6f, 0x6d, 0x00, 0x00, 0x02, 0x00,
  0x69, 0x73, 0x6f, 0x6d, 0x6d, 0x70, 0x34, 0x31,
  0x00, 0x00, 0x00, 0x08, 0x66, 0x72, 0x65, 0x65, // 'free'
  0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17,
  0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27,
  0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37,
  0x40, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47,
];

final class RawRequestRecord {
  const RawRequestRecord({required this.method, required this.path, required this.headers});

  final String method;
  final String path;
  final Map<String, String> headers;
}

int _headerEnd(List<int> bytes) {
  for (var index = 0; index + 3 < bytes.length; index++) {
    if (bytes[index] == 13 &&
        bytes[index + 1] == 10 &&
        bytes[index + 2] == 13 &&
        bytes[index + 3] == 10) {
      return index;
    }
  }
  return -1;
}

final class RawUpstream {
  RawUpstream({List<int>? initialBytes}) : bytes = Uint8List.fromList(initialBytes ?? mp4);

  final Uint8List bytes;
  String? etag = '"v1"';
  String? lastModified = 'Wed, 21 Oct 2015 07:28:00 GMT';
  String contentType = 'video/mp4';
  String? location;
  int? totalOverride;
  int? statusOverride;
  bool rejectRefererOrOrigin = false;
  bool rejectOriginRequireReferer = false;
  String? contentRangeOverride;
  String? contentLengthOverride;
  int? truncateAfter;
  bool extraByte = false;
  bool overwriteRangeWithHtml = false;
  int? mutateEtagOnCall;
  Completer<void>? gate;
  Completer<void>? tailGate;
  bool observeCancellation = false;
  Completer<void>? cancelled;
  int calls = 0;
  final List<RawRequestRecord> requests = <RawRequestRecord>[];
  ServerSocket? _server;
  final Set<Socket> _sockets = <Socket>{};

  int get port => _server!.port;

  Uri get sourceUri => Uri.parse('http://127.0.0.1:$port/fixed/video.mp4');

  static Future<RawUpstream> start({List<int>? initialBytes}) async {
    final upstream = RawUpstream(initialBytes: initialBytes);
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    upstream._server = server;
    server.listen(upstream._accept, onError: (Object error) {});
    return upstream;
  }

  void _accept(Socket socket) {
    _sockets.add(socket);
    unawaited(_handle(socket));
  }

  void _markCancelled() {
    if (!observeCancellation) return;
    final completer = cancelled ??= Completer<void>();
    if (!completer.isCompleted) completer.complete();
  }

  Future<void> _handle(Socket socket) async {
    final closed = Completer<void>();
    final headerCompleter = Completer<List<int>>();
    final buffer = <int>[];
    final subscription = socket.listen(
      (List<int> chunk) {
        buffer.addAll(chunk);
        if (headerCompleter.isCompleted) return;
        final end = _headerEnd(buffer);
        if (end >= 0) {
          headerCompleter.complete(List<int>.from(buffer.sublist(0, end)));
        }
      },
      onDone: () {
        if (!headerCompleter.isCompleted) {
          headerCompleter.completeError(const SocketException('closed'));
        }
        if (!closed.isCompleted) closed.complete();
      },
      onError: (Object error) {
        if (!headerCompleter.isCompleted) {
          headerCompleter.completeError(const SocketException('error'));
        }
        if (!closed.isCompleted) closed.complete();
      },
    );
    try {
      final headerBytes = await headerCompleter.future;
      await _respond(socket, headerBytes, closed);
    } catch (_) {
      if (closed.isCompleted) _markCancelled();
    } finally {
      try {
        await subscription.cancel();
      } catch (_) {
        // Socket already closed.
      }
      _sockets.remove(socket);
      socket.destroy();
    }
  }

  Future<void> _respond(Socket socket, List<int> headerBytes, Completer<void> closed) async {
    final lines = latin1.decode(headerBytes).split('\r\n');
    final requestLine = lines.first.split(' ');
    final method = requestLine.isNotEmpty ? requestLine[0] : '';
    final path = requestLine.length > 1 ? requestLine[1] : '';
    final headers = <String, String>{};
    for (final line in lines.skip(1)) {
      final colon = line.indexOf(':');
      if (colon > 0) {
        headers[line.substring(0, colon).trim().toLowerCase()] = line.substring(colon + 1).trim();
      }
    }
    calls++;
    requests.add(RawRequestRecord(method: method, path: path, headers: headers));
    final mutateCall = mutateEtagOnCall;
    if (mutateCall != null && calls == mutateCall) {
      etag = '"v2"';
      bytes.fillRange(16, bytes.length, 0xee);
    }
    final pendingGate = gate;
    if (pendingGate != null) {
      await Future.any<void>(<Future<void>>[pendingGate.future, closed.future]);
      if (closed.isCompleted) {
        _markCancelled();
        return;
      }
    }
    if (closed.isCompleted) {
      _markCancelled();
      return;
    }
    if (rejectRefererOrOrigin &&
        (headers.containsKey('referer') || headers.containsKey('origin'))) {
      socket.add(
        latin1.encode(
          'HTTP/1.1 403 X\r\n'
          'Content-Length: 0\r\n'
          'Connection: close\r\n\r\n',
        ),
      );
      await socket.flush();
      await socket.close();
      return;
    }
    if (rejectOriginRequireReferer &&
        (headers.containsKey('origin') || !headers.containsKey('referer'))) {
      socket.add(
        latin1.encode(
          'HTTP/1.1 403 X\r\n'
          'Content-Length: 0\r\n'
          'Connection: close\r\n\r\n',
        ),
      );
      await socket.flush();
      await socket.close();
      return;
    }
    if (statusOverride != null) {
      final status = statusOverride!;
      final body = status == 200 ? bytes : Uint8List(0);
      final validator = etag == null ? '' : 'ETag: $etag\r\n';
      socket.add(
        latin1.encode(
          'HTTP/1.1 $status X\r\n'
          '$validator'
          'Content-Type: video/mp4\r\n'
          'Content-Length: ${body.length}\r\n'
          'Connection: close\r\n\r\n',
        ),
      );
      if (body.isNotEmpty) {
        socket.add(body);
      }
      await socket.flush();
      await socket.close();
      return;
    }
    final rangeHeader = headers['range'];
    final match = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(rangeHeader ?? '');
    if (match == null) {
      socket.add(
        latin1.encode(
          'HTTP/1.1 400 X\r\n'
          'Content-Length: 0\r\n'
          'Connection: close\r\n\r\n',
        ),
      );
      await socket.flush();
      await socket.close();
      return;
    }
    final start = int.parse(match.group(1)!);
    final end = int.parse(match.group(2)!);
    final expected = end - start + 1;
    final effectiveTotal = totalOverride ?? bytes.length;
    var body = Uint8List(expected);
    if (overwriteRangeWithHtml) {
      final html = utf8.encode('<html></html>');
      for (var index = 0; index < expected; index++) {
        body[index] = html[index % html.length];
      }
    } else if (start + expected <= bytes.length) {
      body.setRange(0, expected, bytes, start);
    } else if (start < bytes.length) {
      final available = bytes.length - start;
      body.setRange(0, available, bytes, start);
    }
    if (extraByte && start + expected < bytes.length) {
      final extended = Uint8List(expected + 1);
      extended.setRange(0, expected, body, 0);
      extended[expected] = bytes[start + expected];
      body = extended;
    }
    final truncate = truncateAfter;
    if (truncate != null && truncate < body.length) {
      body = Uint8List.sublistView(body, 0, truncate);
    }
    final mediaType = overwriteRangeWithHtml ? 'text/html' : contentType;
    final contentRange = contentRangeOverride ?? 'bytes $start-$end/$effectiveTotal';
    String? lengthHeader;
    if (contentLengthOverride != null) {
      if (contentLengthOverride!.isNotEmpty) {
        lengthHeader = contentLengthOverride;
      }
    } else if (truncate != null) {
      lengthHeader = expected.toString();
    } else {
      lengthHeader = body.length.toString();
    }
    final head = StringBuffer('HTTP/1.1 206 X\r\n');
    head.write('Content-Type: $mediaType\r\n');
    head.write('Content-Range: $contentRange\r\n');
    if (lengthHeader != null) {
      head.write('Content-Length: $lengthHeader\r\n');
    }
    if (location != null) head.write('Content-Location: $location\r\n');
    if (etag != null) {
      head.write('ETag: ${etag!}\r\n');
    }
    if (lastModified != null) {
      head.write('Last-Modified: ${lastModified!}\r\n');
    }
    head.write('Connection: close\r\n\r\n');
    socket.add(latin1.encode(head.toString()));
    if (tailGate != null && body.length > 16) {
      socket.add(body.sublist(0, 8));
      await socket.flush();
      await tailGate!.future;
      socket.add(body.sublist(8));
    } else {
      socket.add(body);
    }
    await socket.flush();
    await socket.close();
  }

  Future<void> close() async {
    final server = _server;
    _server = null;
    for (final socket in _sockets.toList(growable: false)) {
      socket.destroy();
    }
    _sockets.clear();
    if (server != null) {
      await server.close();
    }
  }
}

StreamTransport newTransport() {
  final transport = StreamTransport(
    allowedHosts: const <String>{'127.0.0.1'},
    addressPolicy: loopbackPolicy,
    timeout: const Duration(seconds: 4),
    maxResponseBytes: 1024 * 1024,
    maxConcurrentRequests: 4,
    minimumRequestInterval: Duration.zero,
  );
  addTearDown(transport.close);
  return transport;
}

StreamRangeLeaseManager newManager({
  StreamTransport? transport,
  int maxChunkBytes = 16,
  int maxFetchBytes = 16,
}) {
  final manager = StreamRangeLeaseManager(
    transport: transport ?? newTransport(),
    addressPolicy: loopbackPolicy,
    maxChunkBytes: maxChunkBytes,
    maxFetchBytes: maxFetchBytes,
  );
  addTearDown(manager.close);
  return manager;
}

Future<({StreamRangeLeaseManager manager, StreamRangeLease lease})> startLease(
  RawUpstream upstream, {
  Map<String, String> headers = const <String, String>{},
  int maxChunkBytes = 16,
  int maxFetchBytes = 16,
}) async {
  final manager = newManager(maxChunkBytes: maxChunkBytes, maxFetchBytes: maxFetchBytes);
  final lease = await manager.open(sourceUri: upstream.sourceUri, headers: headers);
  addTearDown(lease.release);
  return (manager: manager, lease: lease);
}

Future<RawUpstream> startUpstream({List<int>? initialBytes}) async {
  final upstream = await RawUpstream.start(initialBytes: initialBytes);
  addTearDown(upstream.close);
  return upstream;
}

final class ResponseView {
  const ResponseView({required this.status, required this.headers, required this.body});

  final int status;
  final Map<String, String> headers;
  final Uint8List body;
}

Future<ResponseView> getLocal(
  Uri uri, {
  String method = 'GET',
  Map<String, String> headers = const <String, String>{},
}) async {
  final client = HttpClient()
    ..findProxy = ((_) => 'DIRECT')
    ..autoUncompress = false;
  try {
    final request = await client.openUrl(method, uri);
    request.followRedirects = false;
    request.persistentConnection = false;
    for (final entry in headers.entries) {
      request.headers.set(entry.key, entry.value);
    }
    final response = await request.close();
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response) {
      builder.add(chunk);
    }
    final responseHeaders = <String, String>{};
    response.headers.forEach((name, values) {
      responseHeaders[name.toLowerCase()] = values.join(', ');
    });
    return ResponseView(
      status: response.statusCode,
      headers: responseHeaders,
      body: builder.takeBytes(),
    );
  } finally {
    client.close(force: true);
  }
}

Future<ResponseView> rawRequest(int port, String raw) async {
  final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
  try {
    socket.add(latin1.encode(raw));
    final builder = BytesBuilder(copy: false);
    try {
      await for (final chunk in socket) {
        builder.add(chunk);
        final text = latin1.decode(builder.toBytes());
        final separator = text.indexOf('\r\n\r\n');
        if (separator >= 0) {
          final header = text.substring(0, separator);
          final match = RegExp(r'content-length:\s*(\d+)', caseSensitive: false).firstMatch(header);
          if (match == null) {
            if (text.length > separator + 4) break;
          } else {
            final expected = int.parse(match.group(1)!);
            final bodyLength = builder.toBytes().length - separator - 4;
            if (bodyLength >= expected) break;
          }
        }
      }
    } on IOException {
      // Aborted responses may close the socket before the declared length.
    }
    final text = latin1.decode(builder.toBytes());
    final separator = text.indexOf('\r\n\r\n');
    if (separator < 0) {
      return ResponseView(status: 0, headers: const <String, String>{}, body: Uint8List(0));
    }
    final lines = text.substring(0, separator).split('\r\n');
    final status = int.parse(lines.first.split(' ')[1]);
    final headers = <String, String>{};
    for (final line in lines.skip(1)) {
      final colon = line.indexOf(':');
      if (colon > 0) {
        headers[line.substring(0, colon).trim().toLowerCase()] = line.substring(colon + 1).trim();
      }
    }
    return ResponseView(
      status: status,
      headers: headers,
      body: Uint8List.fromList(latin1.encode(text.substring(separator + 4))),
    );
  } finally {
    socket.destroy();
  }
}

Map<String, String> range(int start, [int? end]) => <String, String>{
  'range': end == null ? 'bytes=$start-' : 'bytes=$start-$end',
};

Future<void> waitUntil(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 3),
  String reason = 'condition',
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Timed out waiting for $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  setUp(StreamCdnHeaderPolicyCache.shared.clear);
  HttpOverrides.global = null;

  group('negative-first lease construction', () {
    test('rejects non-MP4 manifests and upstream redirects before exposing a lease URL', () async {
      final badPayloads = <({List<int>? initialBytes, String contentType})>[
        (initialBytes: null, contentType: 'application/vnd.apple.mpegurl'),
        (initialBytes: null, contentType: 'text/html'),
        (initialBytes: utf8.encode('#EXTM3U\n#EXTINF:4,\nseg.ts\n'), contentType: 'video/mp4'),
        (
          initialBytes: const <int>[
            0x00,
            0x00,
            0x00,
            0x18,
            0x6d,
            0x6f,
            0x6f,
            0x76,
            0x00,
            0x00,
            0x00,
            0x00,
            0x00,
            0x00,
            0x00,
            0x00,
          ],
          contentType: 'video/mp4',
        ),
      ];
      for (final payload in badPayloads) {
        final upstream = await startUpstream(initialBytes: payload.initialBytes);
        upstream.contentType = payload.contentType;
        final manager = newManager();
        await expectLater(
          manager.open(sourceUri: upstream.sourceUri),
          throwsA(isA<StreamRangeLeaseException>()),
        );
        await manager.close();
      }
      for (final status in <int>[301, 302, 304, 403, 416]) {
        final upstream = await startUpstream();
        upstream.statusOverride = status;
        final manager = newManager();
        await expectLater(
          manager.open(sourceUri: upstream.sourceUri),
          throwsA(
            isA<StreamRangeLeaseException>().having(
              (error) => error.reason,
              'reason',
              status == 403
                  ? equals(StreamRangeLeaseError.upstreamRejected)
                  : isNot(StreamRangeLeaseError.upstreamRejected),
            ),
          ),
        );
        await manager.close();
      }
    });

    test(
      'accepts safe signed queries and rejects fragments, userinfo and invalid headers',
      () async {
        final upstream = await startUpstream();
        final manager = newManager();
        for (final uri in <Uri>[
          Uri.parse('http://user:pass@127.0.0.1:${upstream.port}/fixed/video.mp4'),
          Uri.parse('http://127.0.0.1:${upstream.port}/fixed/video.mp4#frag'),
          Uri.parse('ftp://127.0.0.1:${upstream.port}/fixed/video.mp4'),
          Uri.parse(
            'http://127.0.0.1:${upstream.port}/fixed/video.mp4'
            '?token=ok%0d%0aX-Injected:1',
          ),
          Uri.parse(
            'http://127.0.0.1:${upstream.port}/fixed/video.mp4'
            '?x=${'a' * 4100}',
          ),
        ]) {
          await expectLater(
            manager.open(sourceUri: uri),
            throwsA(isA<StreamRangeLeaseException>()),
          );
        }
        await expectLater(
          manager.open(
            sourceUri: upstream.sourceUri,
            headers: const <String, String>{'X-Test': 'bad\r\nInjected: 1'},
          ),
          throwsA(isA<StreamRangeLeaseException>()),
        );
        expect(upstream.calls, 0);
        final ignoredExtras = await manager.open(
          sourceUri: upstream.sourceUri,
          headers: const <String, String>{
            'Range': 'bytes=0-1',
            'Accept-Encoding': 'gzip',
            'Host': 'evil.example',
            'Cookie': 'session=secret',
            'TE': 'trailers',
            'User-Agent': 'VelaRange/1.0',
            'Accept-Language': 'zh-CN',
          },
        );
        addTearDown(ignoredExtras.release);
        final forwarded = upstream.requests.last.headers;
        expect(forwarded['user-agent'], 'VelaRange/1.0');
        expect(forwarded['accept-language'], 'zh-CN');
        expect(forwarded['host'], '127.0.0.1:${upstream.port}');
        expect(forwarded['cookie'], 'session=secret');
        expect(forwarded.containsKey('te'), isFalse);
        await ignoredExtras.release();
        await manager.close();

        final signedManager = newManager();
        final signedUri = Uri.parse(
          'http://127.0.0.1:${upstream.port}/fixed/video.mp4'
          '?token=signed-token&expires=1999999999&sig=abc123',
        );
        final lease = await signedManager.open(sourceUri: signedUri);
        addTearDown(lease.release);
        expect(lease.totalBytes, mp4.length);
        expect(upstream.requests.last.headers['range'], 'bytes=0-15');
        expect(
          upstream.requests.last.path,
          '/fixed/video.mp4?token=signed-token&expires=1999999999&sig=abc123',
        );
        await signedManager.close();
      },
    );

    test('retries probe without referer and origin when upstream rejects them', () async {
      final upstream = await startUpstream();
      upstream.rejectRefererOrOrigin = true;
      final manager = newManager();
      final lease = await manager.open(
        sourceUri: upstream.sourceUri,
        headers: const <String, String>{
          'Referer': 'https://example.invalid/page',
          'Origin': 'https://example.invalid',
          'User-Agent': 'VelaRange/1.0',
          'Accept-Encoding': 'gzip',
        },
      );
      addTearDown(lease.release);
      expect(upstream.requests, hasLength(3));
      expect(upstream.requests.first.headers['referer'], 'https://example.invalid/page');
      expect(upstream.requests.first.headers['origin'], 'https://example.invalid');
      expect(upstream.requests[1].headers.containsKey('origin'), isFalse);
      expect(upstream.requests[1].headers['referer'], 'https://example.invalid/page');
      expect(upstream.requests[2].headers.containsKey('referer'), isFalse);
      expect(upstream.requests[2].headers.containsKey('origin'), isFalse);
      expect(upstream.requests[2].headers['user-agent'], 'VelaRange/1.0');

      final response = await getLocal(lease.uri, headers: range(0, 15));
      expect(response.status, 206);
      final forwarded = upstream.requests.last.headers;
      expect(forwarded.containsKey('referer'), isFalse);
      expect(forwarded.containsKey('origin'), isFalse);
      expect(forwarded['user-agent'], 'VelaRange/1.0');
      await manager.close();
    });

    test('adds default desktop browser User-Agent when caller omits it', () async {
      final upstream = await startUpstream();
      final started = await startLease(
        upstream,
        headers: const <String, String>{'Accept-Language': 'zh-CN'},
      );
      final forwarded = upstream.requests.single.headers;
      expect(forwarded['user-agent'], contains('Mozilla/5.0'));
      expect(forwarded['user-agent'], contains('Chrome/'));
      expect(forwarded['accept-language'], 'zh-CN');
      await started.lease.release();
    });

    test('accepts fetch chunks up to two megabytes and rejects larger values', () {
      final defaultManager = StreamRangeLeaseManager(
        transport: newTransport(),
        addressPolicy: loopbackPolicy,
      );
      addTearDown(defaultManager.close);
      expect(defaultManager.maxFetchBytes, 2 * 1024 * 1024);
      final maxManager = StreamRangeLeaseManager(
        transport: newTransport(),
        maxFetchBytes: 2 * 1024 * 1024,
      );
      expect(maxManager.maxFetchBytes, 2 * 1024 * 1024);
      expect(
        () =>
            StreamRangeLeaseManager(transport: newTransport(), maxFetchBytes: 2 * 1024 * 1024 + 1),
        throwsArgumentError,
      );
    });

    test('accepts octet-stream MP4 MIME types after magic validation', () async {
      for (final contentType in <String>['application/octet-stream', 'binary/octet-stream']) {
        final upstream = await startUpstream();
        upstream.contentType = contentType;
        final started = await startLease(upstream);
        expect(started.lease.totalBytes, mp4.length);
        final response = await getLocal(started.lease.uri, headers: range(0, 15));
        expect(response.status, 206, reason: contentType);
        expect(response.body, orderedEquals(mp4.sublist(0, 16)));
        await started.lease.release();
        await started.manager.close();
      }
      final mixed = await startUpstream();
      mixed.contentType = 'application/octet-stream';
      final started = await startLease(mixed);
      mixed.contentType = 'video/mp4';
      final response = await getLocal(started.lease.uri, headers: range(0, 15));
      expect(response.status, 206);
      await started.lease.release();
      await started.manager.close();
    });

    test('accepts missing or weak entity validators and rejects truncated MP4', () async {
      final noValidator = await startUpstream();
      noValidator.etag = null;
      noValidator.lastModified = null;
      final noValidatorLease = await startLease(noValidator);
      expect(noValidatorLease.lease.validatedStrongEtag, isNull);
      await noValidatorLease.lease.release();
      await noValidatorLease.manager.close();

      final weak = await startUpstream();
      weak.etag = 'W/"v1"';
      weak.lastModified = null;
      final weakLease = await startLease(weak);
      expect(weakLease.lease.validatedStrongEtag, isNull);
      await weakLease.lease.release();
      await weakLease.manager.close();

      final short = await startUpstream(initialBytes: mp4.sublist(0, 12));
      await expectLater(
        newManager().open(sourceUri: short.sourceUri),
        throwsA(isA<StreamRangeLeaseException>()),
      );
    });

    test('rejects truncated MP4 payload without room for a following top-level box', () async {
      for (final length in <int>[16, 24]) {
        final truncated = await startUpstream(initialBytes: mp4.sublist(0, length));
        final manager = newManager();
        await expectLater(
          manager.open(sourceUri: truncated.sourceUri),
          throwsA(isA<StreamRangeLeaseException>()),
        );
        await manager.close();
        await truncated.close();
      }
      final complete = await startUpstream();
      final manager = newManager();
      final lease = await manager.open(sourceUri: complete.sourceUri);
      await lease.release();
      await manager.close();
      await complete.close();
    });
  });

  group('loopback lease endpoint policy', () {
    test('enforces strict exact path, token, query, method and Host', () async {
      final upstream = await startUpstream();
      final started = await startLease(
        upstream,
        headers: const <String, String>{'Authorization': 'Bearer fixed-secret-token'},
      );
      final lease = started.lease;
      final uri = lease.uri;
      final good = await getLocal(uri, headers: range(0, 15));
      expect(good.status, 206);
      final callsAfterGood = upstream.calls;
      expect(
        (await getLocal(uri.replace(path: '${uri.path}/'), headers: range(0, 15))).status,
        404,
      );
      expect(
        (await getLocal(uri.replace(path: '${uri.path}.m3u8'), headers: range(0, 15))).status,
        404,
      );
      expect(
        (await getLocal(
          uri.replace(query: 'url=http://example.invalid'),
          headers: range(0, 15),
        )).status,
        403,
      );
      expect(
        (await getLocal(uri.replace(path: '/wrong/video.mp4'), headers: range(0, 15))).status,
        404,
      );
      final headNoRange = await getLocal(uri, method: 'HEAD');
      expect(headNoRange.status, 200);
      expect(headNoRange.headers['content-type'], 'video/mp4');
      expect(headNoRange.headers['content-length'], '${mp4.length}');
      expect(headNoRange.headers['accept-ranges'], 'bytes');
      expect(headNoRange.headers.containsKey('content-range'), isFalse);
      expect(headNoRange.headers.containsKey('etag'), isFalse);
      expect(headNoRange.headers.containsKey('last-modified'), isFalse);
      expect(headNoRange.body, isEmpty);
      final headRange = await getLocal(uri, method: 'HEAD', headers: range(0, 15));
      expect(headRange.status, 206);
      expect(headRange.headers['content-range'], 'bytes 0-15/${mp4.length}');
      expect(headRange.headers['content-length'], '16');
      expect(headRange.headers.containsKey('etag'), isFalse);
      expect(headRange.headers.containsKey('last-modified'), isFalse);
      expect(headRange.body, isEmpty);
      final post = await getLocal(uri, method: 'POST', headers: range(0, 15));
      expect(post.status, 405);
      expect(post.headers['allow'], 'GET, HEAD');
      expect((await getLocal(uri, method: 'OPTIONS', headers: range(0, 15))).status, 405);
      final wrongHost = await rawRequest(
        uri.port,
        'GET ${uri.path} HTTP/1.1\r\n'
        'Host: localhost:${uri.port}\r\n'
        'Range: bytes=0-15\r\n'
        'Connection: close\r\n\r\n',
      );
      expect(wrongHost.status, 403);
      final missingHost = await rawRequest(
        uri.port,
        'GET ${uri.path} HTTP/1.1\r\n'
        'Range: bytes=0-15\r\n'
        'Connection: close\r\n\r\n',
      );
      expect(missingHost.status, anyOf(400, 403));
      final wrongPortHost = await rawRequest(
        uri.port,
        'GET ${uri.path} HTTP/1.1\r\n'
        'Host: 127.0.0.1:${uri.port + 1}\r\n'
        'Range: bytes=0-15\r\n'
        'Connection: close\r\n\r\n',
      );
      expect(wrongPortHost.status, 403);
      expect(upstream.calls, callsAfterGood);
    });

    test('probe retries without Origin while preserving Referer on 403', () async {
      final upstream = await startUpstream();
      upstream.rejectOriginRequireReferer = true;
      final started = await startLease(
        upstream,
        headers: const <String, String>{
          'Referer': 'https://example.invalid/watch',
          'Origin': 'https://example.invalid',
        },
      );
      expect(upstream.requests, hasLength(2));
      expect(upstream.requests[0].headers['origin'], 'https://example.invalid');
      expect(upstream.requests[0].headers['referer'], 'https://example.invalid/watch');
      expect(upstream.requests[1].headers.containsKey('origin'), isFalse);
      expect(upstream.requests[1].headers['referer'], 'https://example.invalid/watch');

      final response = await getLocal(started.lease.uri, headers: range(0, 15));
      expect(response.status, 206);
      expect(response.body, orderedEquals(mp4.sublist(0, 16)));
      expect(upstream.requests.last.headers.containsKey('origin'), isFalse);
      expect(upstream.requests.last.headers['referer'], 'https://example.invalid/watch');
    });
  });
  test('Fix3 chunked 200 is bounded sequential content', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((r) async {
      r.response.headers.set('content-type', 'video/mp4');
      r.response.headers.chunkedTransferEncoding = true;
      r.response.add(mp4);
      await r.response.close();
    });
    final lease = await newManager().open(
      sourceUri: Uri.parse('http://127.0.0.1:${server.port}/file'),
    );
    expect(lease.seekable, isFalse);
    expect((await getLocal(lease.uri, headers: {'Range': 'bytes=0-'})).body, mp4);
    expect((await getLocal(lease.uri, headers: {'Range': 'bytes=1-'})).status, 416);
  });
  for (final mode in ['slot', '403', 'json', '500', 'image', 'text', 'maintenance']) {
    test('Fix3 HLS child $mode', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final gate = Completer<void>();
      addTearDown(gate.complete);
      var calls = 0;
      server.listen((r) async {
        final response = r.response;
        if (r.uri.path.endsWith('m3u8')) {
          response.headers.set('content-type', 'application/vnd.apple.mpegurl');
          response.write('#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\nseg.ts\n#EXT-X-ENDLIST\n');
        } else {
          calls++;
          if (mode == 'slot') await gate.future;
          if (mode == '403' && r.headers.value('origin') != null) {
            response.statusCode = 403;
          } else if (['image', 'text', 'maintenance'].contains(mode) && calls == 1) {
            response.headers.set('content-type', mode == 'image' ? 'image/png' : 'text/plain');
            if (mode == 'image') {
              response.add([0x89, 0x50, 0x4e, 0x47, 13, 10, 26, 10]);
            } else {
              response.write(mode == 'text' ? 'Access denied' : 'Offline for maintenance');
            }
          } else if ((mode == 'json' || mode == '500') && calls == 1) {
            response.statusCode = mode == '500' ? 500 : 200;
            response.headers.set('content-type', 'application/json');
            response.write('{"error":true}');
          } else {
            response.headers.set('content-type', 'video/mp2t');
            response.add([71, 2, 3]);
          }
        }
        await response.close();
      });
      final source = Uri.parse('http://127.0.0.1:${server.port}/media.m3u8');
      final lease = await StreamMediaLease.start(
        sourceUri: source,
        transport: newTransport(),
        headers: {'Origin': 'https://example.invalid', 'Referer': 'https://example.invalid/'},
        maxConcurrentRequests: mode == 'slot' ? 1 : 2,
      );
      addTearDown(lease.release);
      final manifest = await getLocal(lease.manifestUri).timeout(const Duration(seconds: 2));
      if (mode == 'slot') {
        expect(calls, 0);
        return;
      }
      await waitUntil(() => calls > 0);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      if (mode != '403') expect(lease.cachedResourceBytes, 0);
      final segment = Uri.parse(
        utf8.decode(manifest.body).split('\n').firstWhere((l) => l.startsWith('http')),
      );
      expect((await getLocal(segment)).body, [71, 2, 3]);
      expect(calls, 2);
      if (mode == '403') {
        expect(StreamCdnHeaderPolicyCache.shared.lookup(source), StreamCdnHeaderPolicy.noOrigin);
      }
    });
  }
}
