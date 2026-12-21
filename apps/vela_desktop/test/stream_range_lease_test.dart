import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_cdn_header_policy_cache.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_range_lease.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';

const _loopbackPolicy = StreamAddressPolicy.isolatedLoopbackForTesting(
  allowInsecureHttp: true,
);

const _mp4 = <int>[
  0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, // 'ftyp'
  0x69, 0x73, 0x6f, 0x6d, 0x00, 0x00, 0x02, 0x00,
  0x69, 0x73, 0x6f, 0x6d, 0x6d, 0x70, 0x34, 0x31,
  0x00, 0x00, 0x00, 0x08, 0x66, 0x72, 0x65, 0x65, // 'free'
  0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17,
  0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27,
  0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37,
  0x40, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47,
];

final class _RawRequestRecord {
  const _RawRequestRecord({
    required this.method,
    required this.path,
    required this.headers,
  });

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

final class _RawUpstream {
  _RawUpstream({List<int>? initialBytes})
    : bytes = Uint8List.fromList(initialBytes ?? _mp4);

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
  final List<_RawRequestRecord> requests = <_RawRequestRecord>[];
  ServerSocket? _server;
  final Set<Socket> _sockets = <Socket>{};

  int get port => _server!.port;

  Uri get sourceUri => Uri.parse('http://127.0.0.1:$port/fixed/video.mp4');

  static Future<_RawUpstream> start({List<int>? initialBytes}) async {
    final upstream = _RawUpstream(initialBytes: initialBytes);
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

  Future<void> _respond(
    Socket socket,
    List<int> headerBytes,
    Completer<void> closed,
  ) async {
    final lines = latin1.decode(headerBytes).split('\r\n');
    final requestLine = lines.first.split(' ');
    final method = requestLine.isNotEmpty ? requestLine[0] : '';
    final path = requestLine.length > 1 ? requestLine[1] : '';
    final headers = <String, String>{};
    for (final line in lines.skip(1)) {
      final colon = line.indexOf(':');
      if (colon > 0) {
        headers[line.substring(0, colon).trim().toLowerCase()] =
            line.substring(colon + 1).trim();
      }
    }
    calls++;
    requests.add(
      _RawRequestRecord(method: method, path: path, headers: headers),
    );
    final mutateCall = mutateEtagOnCall;
    if (mutateCall != null && calls == mutateCall) {
      etag = '"v2"';
      bytes.fillRange(16, bytes.length, 0xee);
    }
    final pendingGate = gate;
    if (pendingGate != null) {
      await Future.any<void>(<Future<void>>[
        pendingGate.future,
        closed.future,
      ]);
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
    final match = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(
      rangeHeader ?? '',
    );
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
    final contentRange =
        contentRangeOverride ?? 'bytes $start-$end/$effectiveTotal';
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

StreamTransport _newTransport() {
  final transport = StreamTransport(
    allowedHosts: const <String>{'127.0.0.1'},
    addressPolicy: _loopbackPolicy,
    timeout: const Duration(seconds: 4),
    maxResponseBytes: 1024 * 1024,
    maxConcurrentRequests: 4,
    minimumRequestInterval: Duration.zero,
  );
  addTearDown(transport.close);
  return transport;
}

StreamRangeLeaseManager _newManager({
  StreamTransport? transport,
  int maxChunkBytes = 16,
  int maxFetchBytes = 16,
}) {
  final manager = StreamRangeLeaseManager(
    transport: transport ?? _newTransport(),
    addressPolicy: _loopbackPolicy,
    maxChunkBytes: maxChunkBytes,
    maxFetchBytes: maxFetchBytes,
  );
  addTearDown(manager.close);
  return manager;
}

Future<({StreamRangeLeaseManager manager, StreamRangeLease lease})> _startLease(
  _RawUpstream upstream, {
  Map<String, String> headers = const <String, String>{},
  int maxChunkBytes = 16,
  int maxFetchBytes = 16,
}) async {
  final manager = _newManager(
    maxChunkBytes: maxChunkBytes,
    maxFetchBytes: maxFetchBytes,
  );
  final lease = await manager.open(
    sourceUri: upstream.sourceUri,
    headers: headers,
  );
  addTearDown(lease.release);
  return (manager: manager, lease: lease);
}

Future<_RawUpstream> _startUpstream({List<int>? initialBytes}) async {
  final upstream = await _RawUpstream.start(initialBytes: initialBytes);
  addTearDown(upstream.close);
  return upstream;
}

final class _ResponseView {
  const _ResponseView({
    required this.status,
    required this.headers,
    required this.body,
  });

  final int status;
  final Map<String, String> headers;
  final Uint8List body;
}

Future<_ResponseView> _get(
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
    return _ResponseView(
      status: response.statusCode,
      headers: responseHeaders,
      body: builder.takeBytes(),
    );
  } finally {
    client.close(force: true);
  }
}

Future<_ResponseView> _rawRequest(int port, String raw) async {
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
          final match = RegExp(
            r'content-length:\s*(\d+)',
            caseSensitive: false,
          ).firstMatch(header);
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
      return _ResponseView(
        status: 0,
        headers: const <String, String>{},
        body: Uint8List(0),
      );
    }
    final lines = text.substring(0, separator).split('\r\n');
    final status = int.parse(lines.first.split(' ')[1]);
    final headers = <String, String>{};
    for (final line in lines.skip(1)) {
      final colon = line.indexOf(':');
      if (colon > 0) {
        headers[line.substring(0, colon).trim().toLowerCase()] =
            line.substring(colon + 1).trim();
      }
    }
    return _ResponseView(
      status: status,
      headers: headers,
      body: Uint8List.fromList(latin1.encode(text.substring(separator + 4))),
    );
  } finally {
    socket.destroy();
  }
}

Map<String, String> _range(int start, [int? end]) => <String, String>{
  'range': end == null ? 'bytes=$start-' : 'bytes=$start-$end',
};

Future<void> _waitUntil(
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
        (
          initialBytes: utf8.encode('#EXTM3U\n#EXTINF:4,\nseg.ts\n'),
          contentType: 'video/mp4',
        ),
        (
          initialBytes: const <int>[
            0x00, 0x00, 0x00, 0x18, 0x6d, 0x6f, 0x6f, 0x76,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
          ],
          contentType: 'video/mp4',
        ),
      ];
      for (final payload in badPayloads) {
        final upstream = await _startUpstream(
          initialBytes: payload.initialBytes,
        );
        upstream.contentType = payload.contentType;
        final manager = _newManager();
        await expectLater(
          manager.open(sourceUri: upstream.sourceUri),
          throwsA(isA<StreamRangeLeaseException>()),
        );
        await manager.close();
      }
      for (final status in <int>[301, 302, 304, 403, 416]) {
        final upstream = await _startUpstream();
        upstream.statusOverride = status;
        final manager = _newManager();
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

    test('accepts safe signed queries and rejects fragments, userinfo and invalid headers', () async {
      final upstream = await _startUpstream();
      final manager = _newManager();
      for (final uri in <Uri>[
        Uri.parse(
          'http://user:pass@127.0.0.1:${upstream.port}/fixed/video.mp4',
        ),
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

      final signedManager = _newManager();
      final signedUri = Uri.parse(
        'http://127.0.0.1:${upstream.port}/fixed/video.mp4'
        '?token=signed-token&expires=1999999999&sig=abc123',
      );
      final lease = await signedManager.open(sourceUri: signedUri);
      addTearDown(lease.release);
      expect(lease.totalBytes, _mp4.length);
      expect(upstream.requests.last.headers['range'], 'bytes=0-15');
      expect(
        upstream.requests.last.path,
        '/fixed/video.mp4?token=signed-token&expires=1999999999&sig=abc123',
      );
      await signedManager.close();
    });

    test('retries probe without referer and origin when upstream rejects them', () async {
      final upstream = await _startUpstream();
      upstream.rejectRefererOrOrigin = true;
      final manager = _newManager();
      final lease = await manager.open(
        sourceUri: upstream.sourceUri,
        headers: const <String, String>{
          'Referer': 'https://origin.example.test/page',
          'Origin': 'https://origin.example.test',
          'User-Agent': 'VelaRange/1.0',
          'Accept-Encoding': 'gzip',
        },
      );
      addTearDown(lease.release);
      expect(upstream.requests, hasLength(3));
      expect(
        upstream.requests.first.headers['referer'],
        'https://origin.example.test/page',
      );
      expect(
        upstream.requests.first.headers['origin'],
        'https://origin.example.test',
      );
      expect(upstream.requests[1].headers.containsKey('origin'), isFalse);
      expect(
        upstream.requests[1].headers['referer'],
        'https://origin.example.test/page',
      );
      expect(upstream.requests[2].headers.containsKey('referer'), isFalse);
      expect(upstream.requests[2].headers.containsKey('origin'), isFalse);
      expect(upstream.requests[2].headers['user-agent'], 'VelaRange/1.0');

      final response = await _get(lease.uri, headers: _range(0, 15));
      expect(response.status, 206);
      final forwarded = upstream.requests.last.headers;
      expect(forwarded.containsKey('referer'), isFalse);
      expect(forwarded.containsKey('origin'), isFalse);
      expect(forwarded['user-agent'], 'VelaRange/1.0');
      await manager.close();
    });

    test('adds default desktop browser User-Agent when caller omits it', () async {
      final upstream = await _startUpstream();
      final started = await _startLease(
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
        transport: _newTransport(),
        addressPolicy: _loopbackPolicy,
      );
      addTearDown(defaultManager.close);
      expect(defaultManager.maxFetchBytes, 2 * 1024 * 1024);
      final maxManager = StreamRangeLeaseManager(
        transport: _newTransport(),
        maxFetchBytes: 2 * 1024 * 1024,
      );
      expect(maxManager.maxFetchBytes, 2 * 1024 * 1024);
      expect(
        () => StreamRangeLeaseManager(
          transport: _newTransport(),
          maxFetchBytes: 2 * 1024 * 1024 + 1,
        ),
        throwsArgumentError,
      );
    });

    test('accepts octet-stream MP4 MIME types after magic validation', () async {
      for (final contentType in <String>[
        'application/octet-stream',
        'binary/octet-stream',
      ]) {
        final upstream = await _startUpstream();
        upstream.contentType = contentType;
        final started = await _startLease(upstream);
        expect(started.lease.totalBytes, _mp4.length);
        final response = await _get(
          started.lease.uri,
          headers: _range(0, 15),
        );
        expect(response.status, 206, reason: contentType);
        expect(response.body, orderedEquals(_mp4.sublist(0, 16)));
        await started.lease.release();
        await started.manager.close();
      }
      final mixed = await _startUpstream();
      mixed.contentType = 'application/octet-stream';
      final started = await _startLease(mixed);
      mixed.contentType = 'video/mp4';
      final response = await _get(started.lease.uri, headers: _range(0, 15));
      expect(response.status, 206);
      await started.lease.release();
      await started.manager.close();
    });

    test('accepts missing or weak entity validators and rejects truncated MP4', () async {
      final noValidator = await _startUpstream();
      noValidator.etag = null;
      noValidator.lastModified = null;
      final noValidatorLease = await _startLease(noValidator);
      expect(noValidatorLease.lease.validatedStrongEtag, isNull);
      await noValidatorLease.lease.release();
      await noValidatorLease.manager.close();

      final weak = await _startUpstream();
      weak.etag = 'W/"v1"';
      weak.lastModified = null;
      final weakLease = await _startLease(weak);
      expect(weakLease.lease.validatedStrongEtag, isNull);
      await weakLease.lease.release();
      await weakLease.manager.close();

      final short = await _startUpstream(initialBytes: _mp4.sublist(0, 12));
      await expectLater(
        _newManager().open(sourceUri: short.sourceUri),
        throwsA(isA<StreamRangeLeaseException>()),
      );
    });

    test('rejects truncated MP4 payload without room for a following top-level box', () async {
      for (final length in <int>[16, 24]) {
        final truncated = await _startUpstream(
          initialBytes: _mp4.sublist(0, length),
        );
        final manager = _newManager();
        await expectLater(
          manager.open(sourceUri: truncated.sourceUri),
          throwsA(isA<StreamRangeLeaseException>()),
        );
        await manager.close();
        await truncated.close();
      }
      final complete = await _startUpstream();
      final manager = _newManager();
      final lease = await manager.open(sourceUri: complete.sourceUri);
      await lease.release();
      await manager.close();
      await complete.close();
    });
  });

  group('loopback lease endpoint policy', () {
    test('enforces strict exact path, token, query, method and Host', () async {
      final upstream = await _startUpstream();
      final started = await _startLease(
        upstream,
        headers: const <String, String>{
          'Authorization': 'Bearer fixed-secret-token',
        },
      );
      final lease = started.lease;
      final uri = lease.uri;
      final good = await _get(uri, headers: _range(0, 15));
      expect(good.status, 206);
      final callsAfterGood = upstream.calls;
      expect(
        (await _get(
          uri.replace(path: '${uri.path}/'),
          headers: _range(0, 15),
        )).status,
        404,
      );
      expect(
        (await _get(
          uri.replace(path: '${uri.path}.m3u8'),
          headers: _range(0, 15),
        )).status,
        404,
      );
      expect(
        (await _get(
          uri.replace(query: 'url=http://example.com'),
          headers: _range(0, 15),
        )).status,
        403,
      );
      expect(
        (await _get(
          uri.replace(path: '/wrong/video.mp4'),
          headers: _range(0, 15),
        )).status,
        404,
      );
      final headNoRange = await _get(uri, method: 'HEAD');
      expect(headNoRange.status, 200);
      expect(headNoRange.headers['content-type'], 'video/mp4');
      expect(headNoRange.headers['content-length'], '${_mp4.length}');
      expect(headNoRange.headers['accept-ranges'], 'bytes');
      expect(headNoRange.headers.containsKey('content-range'), isFalse);
      expect(headNoRange.headers.containsKey('etag'), isFalse);
      expect(headNoRange.headers.containsKey('last-modified'), isFalse);
      expect(headNoRange.body, isEmpty);
      final headRange = await _get(
        uri,
        method: 'HEAD',
        headers: _range(0, 15),
      );
      expect(headRange.status, 206);
      expect(headRange.headers['content-range'], 'bytes 0-15/${_mp4.length}');
      expect(headRange.headers['content-length'], '16');
      expect(headRange.headers.containsKey('etag'), isFalse);
      expect(headRange.headers.containsKey('last-modified'), isFalse);
      expect(headRange.body, isEmpty);
      final post = await _get(uri, method: 'POST', headers: _range(0, 15));
      expect(post.status, 405);
      expect(post.headers['allow'], 'GET, HEAD');
      expect(
        (await _get(uri, method: 'OPTIONS', headers: _range(0, 15))).status,
        405,
      );
      final wrongHost = await _rawRequest(
        uri.port,
        'GET ${uri.path} HTTP/1.1\r\n'
        'Host: localhost:${uri.port}\r\n'
        'Range: bytes=0-15\r\n'
        'Connection: close\r\n\r\n',
      );
      expect(wrongHost.status, 403);
      final missingHost = await _rawRequest(
        uri.port,
        'GET ${uri.path} HTTP/1.1\r\n'
        'Range: bytes=0-15\r\n'
        'Connection: close\r\n\r\n',
      );
      expect(missingHost.status, anyOf(400, 403));
      final wrongPortHost = await _rawRequest(
        uri.port,
        'GET ${uri.path} HTTP/1.1\r\n'
        'Host: 127.0.0.1:${uri.port + 1}\r\n'
        'Range: bytes=0-15\r\n'
        'Connection: close\r\n\r\n',
      );
      expect(wrongPortHost.status, 403);
      expect(upstream.calls, callsAfterGood);
    });

    test('rejects browser origins and caller headers and forwards only fixed upstream headers', () async {
      final upstream = await _startUpstream();
      final started = await _startLease(
        upstream,
        headers: const <String, String>{
          'Authorization': 'Bearer fixed-secret-token',
        },
      );
      final uri = started.lease.uri;
      for (final header in <String, String>{
        'origin': 'http://evil.example',
        'referer': 'http://evil.example/page',
        'sec-fetch-site': 'cross-site',
        'sec-fetch-mode': 'no-cors',
        'cookie': 'session=secret',
        'authorization': 'Bearer attacker-token',
        'x-injected': '1',
        'if-range': '"v1"',
      }.entries) {
        final response = await _get(
          uri,
          headers: <String, String>{
            ..._range(0, 15),
            header.key: header.value,
          },
        );
        expect(response.status, 403, reason: header.key);
      }
      expect(upstream.calls, 1);

      final response = await _get(
        uri,
        headers: <String, String>{
          ..._range(0, 15),
          'user-agent': 'mpv/0.39.0',
          'accept': '*/*',
        },
      );
      expect(response.status, 206);
      expect(response.headers.containsKey('etag'), isFalse);
      expect(response.headers.containsKey('last-modified'), isFalse);
      expect(upstream.calls, 2);
      final forwarded = upstream.requests.last.headers;
      expect(forwarded['authorization'], 'Bearer fixed-secret-token');
      expect(forwarded['range'], 'bytes=0-15');
      expect(forwarded['accept-encoding'], 'identity');
      expect(forwarded.containsKey('origin'), isFalse);
      expect(forwarded.containsKey('referer'), isFalse);
      expect(forwarded.containsKey('x-injected'), isFalse);
      expect(forwarded.containsKey('cookie'), isFalse);
      expect(forwarded.containsKey('if-range'), isFalse);
      expect(forwarded['user-agent'], isNot(equals('mpv/0.39.0')));
      expect(
        upstream.requests.every(
          (request) => !request.headers.values.any(
            (value) => value.contains('attacker-token'),
          ),
        ),
        isTrue,
      );
    });

    test('accepts standard harmless mpv headers without forwarding them', () async {
      final upstream = await _startUpstream();
      final started = await _startLease(
        upstream,
        headers: const <String, String>{
          'Authorization': 'Bearer fixed-secret-token',
        },
      );
      final uri = started.lease.uri;
      final response = await _rawRequest(
        uri.port,
        'GET ${uri.path} HTTP/1.1\r\n'
        'Host: 127.0.0.1:${uri.port}\r\n'
        'Range: bytes=0-15\r\n'
        'User-Agent: Lavf/60.16.100\r\n'
        'Accept: */*\r\n'
        'Accept-Language: zh-CN,zh;q=0.9\r\n'
        'Icy-MetaData: 1\r\n'
        'Cache-Control: no-cache\r\n'
        'Pragma: no-cache\r\n'
        'Connection: keep-alive\r\n\r\n',
      );
      expect(response.status, 206);
      expect(response.headers.containsKey('etag'), isFalse);
      expect(response.headers.containsKey('last-modified'), isFalse);
      expect(response.body, orderedEquals(_mp4.sublist(0, 16)));
      final forwarded = upstream.requests.last.headers;
      expect(forwarded['authorization'], 'Bearer fixed-secret-token');
      expect(forwarded['range'], 'bytes=0-15');
      expect(forwarded['accept-encoding'], 'identity');
      expect(forwarded.containsKey('accept-language'), isFalse);
      expect(forwarded.containsKey('icy-metadata'), isFalse);
      expect(forwarded.containsKey('cache-control'), isFalse);
      expect(forwarded.containsKey('pragma'), isFalse);
      expect(forwarded['user-agent'], isNot(equals('Lavf/60.16.100')));

      final callsAfterGet = upstream.calls;
      final mpvHead = await _get(
        uri,
        method: 'HEAD',
        headers: const <String, String>{
          'user-agent': 'mpv/0.39.0',
          'accept': '*/*',
          'accept-encoding': 'identity',
        },
      );
      expect(mpvHead.status, 200);
      expect(mpvHead.headers['content-type'], 'video/mp4');
      expect(mpvHead.headers['content-length'], '${_mp4.length}');
      expect(mpvHead.headers['accept-ranges'], 'bytes');
      expect(mpvHead.headers.containsKey('etag'), isFalse);
      expect(mpvHead.headers.containsKey('last-modified'), isFalse);
      expect(mpvHead.body, isEmpty);
      final mpvHeadRange = await _get(
        uri,
        method: 'HEAD',
        headers: <String, String>{
          ..._range(0, 15),
          'user-agent': 'mpv/0.39.0',
          'accept': '*/*',
        },
      );
      expect(mpvHeadRange.status, 206);
      expect(
        mpvHeadRange.headers['content-range'],
        'bytes 0-15/${_mp4.length}',
      );
      expect(mpvHeadRange.headers['content-length'], '16');
      expect(mpvHeadRange.headers.containsKey('etag'), isFalse);
      expect(mpvHeadRange.body, isEmpty);
      expect(upstream.calls, callsAfterGet);
    });

    test('rejects invalid, missing, multiple and unsatisfiable Range headers', () async {
      final upstream = await _startUpstream();
      final started = await _startLease(upstream);
      final uri = started.lease.uri;
      for (final value in <String>[
        'bytes=0-1,2-3',
        'bytes=-4',
        'bytes=10-5',
        'bytes=a-b',
        'items=0-1',
        'bytes=0 - 1',
      ]) {
        final response = await _get(
          uri,
          headers: <String, String>{'range': value},
        );
        expect(response.status, 400, reason: value);
      }
      final missing = await _get(uri);
      expect(missing.status, 400);
      final tooFar = await _get(
        uri,
        headers: <String, String>{'range': 'bytes=${_mp4.length}-'},
      );
      expect(tooFar.status, 416);
      expect(tooFar.headers['content-range'], 'bytes */${_mp4.length}');
      expect(upstream.calls, 1);
    });

    test('token paths are random and strong per lease', () async {
      final upstream = await _startUpstream();
      final first = await _startLease(upstream);
      final second = await _startLease(upstream);
      final tokenA = first.lease.uri.pathSegments.first;
      final tokenB = second.lease.uri.pathSegments.first;
      expect(tokenA, isNot(equals(tokenB)));
      expect(tokenA.length, greaterThanOrEqualTo(43));
      expect(tokenA, matches(RegExp(r'^[A-Za-z0-9_-]+$')));
      expect(first.lease.uri.pathSegments, hasLength(2));
      expect(first.lease.uri.pathSegments.last, 'video.mp4');
      expect(first.lease.uri.port, isNot(equals(second.lease.uri.port)));
      expect(first.lease.uri.hasQuery, isFalse);
    });
  });

  group('synthetic loopback streaming, seek and upstream validation', () {
    test('F1 cached noOrigin skips the first 403 on the next lease', () async {
      final upstream = await _startUpstream();
      upstream.rejectOriginRequireReferer = true;
      const headers = {
        'Origin': 'https://example.invalid',
        'Referer': 'https://example.invalid/watch',
      };
      await _startLease(upstream, headers: headers);
      expect(upstream.requests, hasLength(2));
      await _startLease(upstream, headers: headers);
      expect(upstream.requests, hasLength(3));
      expect(upstream.requests.last.headers['origin'], isNull);
      expect(upstream.requests.last.headers['referer'], headers['Referer']);
    });

    test('F1 bytes=0- serves probe immediately and continues without fetching it twice', () async {
      final upstream = await _startUpstream();
      final started = await _startLease(upstream);
      final gate = upstream.gate = Completer<void>();
      final client = HttpClient()..findProxy = (_) => 'DIRECT';
      addTearDown(() => client.close(force: true));
      addTearDown(() { if (!gate.isCompleted) gate.complete(); });
      final request = await client.getUrl(started.lease.uri);
      request.headers.set('Range', 'bytes=0-');
      final response = await request.close().timeout(const Duration(seconds: 2));
      expect(response.statusCode, 206);
      final bytes = <int>[];
      await for (final chunk in response.timeout(const Duration(seconds: 2))) {
        bytes.addAll(chunk);
        if (!gate.isCompleted && bytes.length >= 16) {
          expect(bytes, _mp4.take(16));
          gate.complete();
        }
      }
      expect(bytes, _mp4);
      expect(upstream.requests.map((r) => r.headers['range']),
          ['bytes=0-15', 'bytes=16-31', 'bytes=32-47', 'bytes=48-63']);
    });

    test('forward and backward seeks stream exact bounded bytes with 206 metadata', () async {
      final upstream = await _startUpstream();
      final started = await _startLease(
        upstream,
        maxChunkBytes: 5,
        maxFetchBytes: 16,
      );
      final uri = started.lease.uri;
      expect(uri.scheme, 'http');
      expect(uri.host, '127.0.0.1');

      final first = await _get(uri, headers: _range(0, 15));
      expect(first.status, 206);
      expect(first.headers['content-type'], 'video/mp4');
      expect(first.headers['content-range'], 'bytes 0-15/${_mp4.length}');
      expect(first.headers['content-length'], '16');
      expect(first.headers.containsKey('etag'), isFalse);
      expect(first.headers.containsKey('last-modified'), isFalse);
      expect(first.body, orderedEquals(_mp4.sublist(0, 16)));

      final forward = await _get(uri, headers: _range(24, 39));
      expect(forward.status, 206);
      expect(forward.headers['content-range'], 'bytes 24-39/${_mp4.length}');
      expect(forward.headers['content-length'], '16');
      expect(forward.body, orderedEquals(_mp4.sublist(24, 40)));

      final openEnded = await _get(uri, headers: _range(_mp4.length - 8));
      expect(openEnded.status, 206);
      expect(
        openEnded.headers['content-range'],
        'bytes ${_mp4.length - 8}-${_mp4.length - 1}/${_mp4.length}',
      );
      expect(openEnded.body, orderedEquals(_mp4.sublist(_mp4.length - 8)));

      final backward = await _get(uri, headers: _range(8, 23));
      expect(backward.status, 206);
      expect(backward.headers['content-range'], 'bytes 8-23/${_mp4.length}');
      expect(backward.body, orderedEquals(_mp4.sublist(8, 24)));

      final clamped = await _get(uri, headers: _range(32, 9999));
      expect(clamped.status, 206);
      expect(
        clamped.headers['content-range'],
        'bytes 32-${_mp4.length - 1}/${_mp4.length}',
      );
      expect(clamped.body, orderedEquals(_mp4.sublist(32)));
      expect(
        upstream.requests.skip(1).map((request) => request.headers['range']).toList(),
        <String>[
          'bytes=0-15',
          'bytes=24-39',
          'bytes=56-63',
          'bytes=8-23',
          'bytes=32-47',
          'bytes=48-63',
        ],
      );
    });

    test('non-206, bad Content-Range, bad length, entity changes and manifests fail closed', () async {
      final mutators = <String, void Function(_RawUpstream)>{
        'status200': (upstream) {
          upstream.statusOverride = 200;
        },
        'status302': (upstream) {
          upstream.statusOverride = 302;
        },
        'wrongRange': (upstream) {
          upstream.contentRangeOverride = 'bytes 0-14/${_mp4.length}';
        },
        'wrongLength': (upstream) {
          upstream.contentLengthOverride = '99';
        },
        'changedType': (upstream) {
          upstream.contentType = 'text/html';
        },
        'changedTotal': (upstream) {
          upstream.totalOverride = 100;
        },
        'htmlRange': (upstream) {
          upstream.overwriteRangeWithHtml = true;
        },
      };
      for (final entry in mutators.entries) {
        final upstream = await _startUpstream();
        final started = await _startLease(upstream);
        entry.value(upstream);
        final response = await _get(
          started.lease.uri,
          headers: _range(24, 39),
        );
        expect(response.status, 502, reason: entry.key);
        expect(
          response.headers.containsKey('location'),
          isFalse,
          reason: entry.key,
        );
        expect(
          utf8.decode(response.body),
          isNot(contains('<html>')),
          reason: entry.key,
        );
        if (entry.key == 'status200') {
          expect(response.body, isNot(orderedEquals(_mp4)));
          expect(response.body.length, isNot(equals(_mp4.length)));
        }
        await started.lease.release();
        await started.manager.close();
      }
    });

    test('accepts exact ranges with missing length or weak validator changes', () async {
      for (final mutate in <void Function(_RawUpstream)>[
        (upstream) => upstream.contentLengthOverride = '',
        (upstream) => upstream.etag = 'W/"v2"',
        (upstream) => upstream.etag = null,
        (upstream) => upstream.etag = 'W/"v1"',
        (upstream) => upstream.etag = 'w/"v1"',
        (upstream) => upstream.lastModified = 'Thu, 22 Oct 2015 07:28:00 GMT',
      ]) {
        final upstream = await _startUpstream();
        final started = await _startLease(upstream);
        mutate(upstream);
        final response = await _get(
          started.lease.uri,
          headers: _range(24, 39),
        );
        expect(response.status, 206);
        expect(response.body, orderedEquals(_mp4.sublist(24, 40)));
        await started.lease.release();
        await started.manager.close();
      }
    });

    test('seekable MP4 forwards first bytes before upstream completes', () async {
      final upstream = await _startUpstream();
      final started = await _startLease(upstream, maxFetchBytes: 64);
      final gate = upstream.tailGate = Completer<void>();
      final client = HttpClient()..findProxy = (_) => 'DIRECT';
      try {
        final request = await client.getUrl(started.lease.uri);
        request.headers.set('Range', 'bytes=0-63');
        final response = await request.close().timeout(const Duration(seconds: 2));
        expect(response.statusCode, 206);
        final body = StreamIterator(response);
        expect(await body.moveNext().timeout(const Duration(seconds: 2)), isTrue);
        expect(body.current, orderedEquals(_mp4.take(8)));
        final bytes = [...body.current];
        gate.complete();
        while (await body.moveNext()) {
          bytes.addAll(body.current);
        }
        expect(bytes, orderedEquals(_mp4));
      } finally {
        if (!gate.isCompleted) gate.complete();
        client.close(force: true);
      }
    });

    test('short read and over-read abort instead of completing declared length', () async {
      final shortUpstream = await _startUpstream();
      final shortStarted = await _startLease(shortUpstream);
      shortUpstream.truncateAfter = 4;
      final shortUri = shortStarted.lease.uri;
      final shortResponse = await _get(shortUri, headers: _range(0, 15));
      expect(shortResponse.status, 502);
      expect(shortResponse.body, isNot(orderedEquals(_mp4.sublist(0, 4))));
      await shortStarted.lease.release();
      await shortStarted.manager.close();

      final overUpstream = await _startUpstream();
      final overStarted = await _startLease(overUpstream);
      overUpstream.extraByte = true;
      final overResponse = await _get(
        overStarted.lease.uri,
        headers: _range(0, 15),
      );
      expect(overResponse.status, 502);
      await overStarted.lease.release();
      await overStarted.manager.close();
    });

    test('client disconnect cancels upstream and release destroys the lease', () async {
      final upstream = await _startUpstream();
      upstream.observeCancellation = true;
      final started = await _startLease(upstream);
      final lease = started.lease;
      final uri = lease.uri;
      upstream.gate = Completer<void>();
      final socket = await Socket.connect(InternetAddress.loopbackIPv4, uri.port);
      socket.add(
        latin1.encode(
          'GET ${uri.path} HTTP/1.1\r\n'
          'Host: 127.0.0.1:${uri.port}\r\n'
          'User-Agent: mpv/0.39.0\r\n'
          'Accept: */*\r\n'
          'Range: bytes=0-15\r\n'
          'Connection: close\r\n\r\n',
        ),
      );
      await _waitUntil(
        () => upstream.calls >= 2,
        reason: 'upstream range request',
      );
      socket.destroy();
      await _waitUntil(
        () => upstream.cancelled?.isCompleted ?? false,
        reason: 'disconnect cancellation',
      );
      final releasedUri = lease.uri;
      await lease.release();
      expect(lease.isReleased, isTrue);
      expect(() => lease.uri, throwsA(isA<StateError>()));
      await expectLater(
        _get(releasedUri, headers: _range(0, 15)),
        throwsA(isA<IOException>()),
      );
      final calls = upstream.calls;
      await started.manager.close();
      expect(upstream.calls, calls);
      expect(upstream.calls, 2);
    });

    test('release cancels active streaming requests and never leaks sensitive strings', () async {
      final upstream = await _startUpstream();
      upstream.observeCancellation = true;
      final started = await _startLease(
        upstream,
        headers: const <String, String>{
          'Authorization': 'Bearer fixed-secret-token',
        },
      );
      final lease = started.lease;
      final uri = lease.uri;
      final token = uri.pathSegments.first;
      expect(lease.toString().contains(token), isFalse);
      expect(lease.toString().contains('fixed-secret-token'), isFalse);
      expect(lease.toString().contains('127.0.0.1'), isFalse);
      expect(lease.toString().contains('video.mp4'), isFalse);
      upstream.gate = Completer<void>();
      final pending = expectLater(
        _get(uri, headers: _range(0, 15)),
        throwsA(anything),
      );
      await _waitUntil(
        () => upstream.calls >= 2,
        reason: 'upstream range request',
      );
      await lease.release();
      await lease.release();
      await pending;
      await _waitUntil(
        () => upstream.cancelled?.isCompleted ?? false,
        reason: 'release cancellation',
      );
      expect(lease.isReleased, isTrue);
      await expectLater(
        _get(uri, headers: _range(0, 15)),
        throwsA(isA<IOException>()),
      );
    });

    test('cancellation during probe aborts immediately and closes the probe request', () async {
      final upstream = await _startUpstream();
      upstream.observeCancellation = true;
      upstream.gate = Completer<void>();
      final manager = _newManager();
      final cancellation = StreamRequestCancellation();
      final future = manager.open(
        sourceUri: upstream.sourceUri,
        cancellation: cancellation,
      );
      final expectation = expectLater(
        future,
        throwsA(
          isA<StreamRangeLeaseException>().having(
            (error) => error.reason,
            'reason',
            StreamRangeLeaseError.cancelled,
          ),
        ),
      );
      await _waitUntil(
        () => upstream.calls == 1,
        reason: 'probe request started',
      );
      cancellation.cancel();
      await expectation;
      await _waitUntil(
        () => upstream.cancelled?.isCompleted ?? false,
        reason: 'probe cancellation propagated',
      );
      expect(upstream.calls, 1);
      await manager.close();
    });

    test('upstream failure and failed-open paths release cleanly', () async {
      final upstream = await _startUpstream();
      final started = await _startLease(upstream);
      upstream.statusOverride = 500;
      final failed = await _get(
        started.lease.uri,
        headers: _range(0, 15),
      );
      expect(failed.status, 502);
      final leasedUri = started.lease.uri;
      await started.lease.release();
      expect(started.lease.isReleased, isTrue);
      expect(() => started.lease.uri, throwsA(isA<StateError>()));
      await expectLater(
        _get(leasedUri, headers: _range(0, 15)),
        throwsA(isA<IOException>()),
      );

      final bad = await _startUpstream();
      bad.contentType = 'application/vnd.apple.mpegurl';
      final manager = _newManager();
      await expectLater(
        manager.open(sourceUri: bad.sourceUri),
        throwsA(isA<StreamRangeLeaseException>()),
      );
      await manager.close();
      await expectLater(
        manager.open(sourceUri: bad.sourceUri),
        throwsA(
          isA<StreamRangeLeaseException>().having(
            (error) => error.reason,
            'reason',
            StreamRangeLeaseError.closed,
          ),
        ),
      );
    });

    test('exposes raw quoted strong ETag internally and isolates weak ETags', () async {
      final upstream = await _startUpstream();
      upstream.etag = '"strong-etag-isolated"';
      final started = await _startLease(
        upstream,
        headers: const <String, String>{
          'Authorization': 'Bearer fixed-secret-token',
        },
      );
      final lease = started.lease;
      expect(lease.validatedStrongEtag, '"strong-etag-isolated"');
      expect(lease.toString().contains('strong-etag-isolated'), isFalse);
      expect(lease.toString().contains('"'), isFalse);
      expect(lease.toString().contains('fixed-secret-token'), isFalse);

      final response = await _get(
        lease.uri,
        headers: <String, String>{
          ..._range(0, 15),
          'user-agent': 'mpv/0.39.0',
          'accept': '*/*',
        },
      );
      expect(response.status, 206);
      expect(response.headers.containsKey('etag'), isFalse);
      expect(response.headers.containsKey('last-modified'), isFalse);
      expect(response.body, orderedEquals(_mp4.sublist(0, 16)));
      final head = await _get(
        lease.uri,
        method: 'HEAD',
        headers: const <String, String>{'user-agent': 'mpv/0.39.0'},
      );
      expect(head.status, 200);
      expect(head.headers.containsKey('etag'), isFalse);
      expect(lease.validatedStrongEtag, '"strong-etag-isolated"');

      upstream.etag = 'W/"strong-etag-isolated"';
      final weakAfterProbe = await _get(
        lease.uri,
        headers: _range(16, 31),
      );
      expect(weakAfterProbe.status, 206);
      expect(weakAfterProbe.headers.containsKey('etag'), isFalse);
      expect(lease.validatedStrongEtag, '"strong-etag-isolated"');

      final weakOnly = await _startUpstream();
      weakOnly.etag = 'W/"v1"';
      weakOnly.lastModified = null;
      final weakStarted = await _startLease(weakOnly);
      expect(weakStarted.lease.validatedStrongEtag, isNull);
      await weakStarted.lease.release();
      await weakStarted.manager.close();

      final weakWithDate = await _startUpstream();
      weakWithDate.etag = 'w/"v1"';
      final weakWithDateStarted = await _startLease(weakWithDate);
      expect(weakWithDateStarted.lease.validatedStrongEtag, isNull);
      await weakWithDateStarted.lease.release();
      await weakWithDateStarted.manager.close();

      final lastModifiedOnly = await _startUpstream();
      lastModifiedOnly.etag = null;
      final fallback = await _startLease(lastModifiedOnly);
      expect(fallback.lease.validatedStrongEtag, isNull);
      final fallbackResponse = await _get(
        fallback.lease.uri,
        headers: _range(0, 15),
      );
      expect(fallbackResponse.status, 206);
      expect(fallbackResponse.headers.containsKey('last-modified'), isFalse);
    });

    test('entity conflict revokes concurrent readers and blocks further seeks', () async {
      final upstream = await _startUpstream();
      final lease = (await _startLease(upstream)).lease;
      final uri = lease.uri;
      final gate = upstream.gate = Completer<void>();
      final first = expectLater(
        _get(uri, headers: _range(0, 15)),
        throwsA(isA<IOException>()),
      );
      try {
        await _waitUntil(() => upstream.calls == 2, reason: 'blocked reader');
        upstream.gate = null;
        upstream.etag = '"replacement"';
        upstream.bytes.fillRange(16, upstream.bytes.length, 0xee);
        final rejected = await _get(uri, headers: _range(16, 31));
        expect(rejected.status, 502);
        expect(utf8.decode(rejected.body), StreamRangeLeaseError.entityChanged.safeMessage);
        await first.timeout(const Duration(seconds: 2));
        await expectLater(_get(uri, headers: _range(32, 47)), throwsA(isA<IOException>()));
        expect(upstream.calls, 3);
      } finally {
        gate.complete();
      }
    });

    test('mid-stream strong ETag change truncates before replacement bytes', () async {
      final upstream = await _startUpstream();
      final started = await _startLease(
        upstream,
        maxChunkBytes: 16,
        maxFetchBytes: 16,
      );
      final lease = started.lease;
      expect(lease.validatedStrongEtag, '"v1"');
      upstream.mutateEtagOnCall = 3;
      final uri = lease.uri;
      final response = await _rawRequest(
        uri.port,
        'GET ${uri.path} HTTP/1.1\r\n'
        'Host: 127.0.0.1:${uri.port}\r\n'
        'Range: bytes=0-31\r\n'
        'Connection: close\r\n\r\n',
      );
      expect(response.status, 206);
      expect(response.headers['content-length'], '32');
      expect(response.body, orderedEquals(_mp4.sublist(0, 16)));
      expect(lease.isReleased, isTrue);
      expect(lease.validatedStrongEtag, isNull);
      expect(upstream.calls, 3);
    });

    for (final change in ['strong ETag', 'total length', 'resource path', 'sequential ETag', 'late strong ETag']) {
      test('entity conflict invalidates lease before forwarding $change', () async {
        final upstream = await _startUpstream();
        final sequential = change == 'sequential ETag';
        if (sequential) upstream.statusOverride = 200;
        if (change == 'late strong ETag') upstream.etag = null;
        if (change == 'resource path') upstream.location = '/assets/a.mp4?sig=1';
        final lease = (await _startLease(upstream)).lease;
        final uri = lease.uri;
        upstream.etag = '"v1"';
        if (upstream.location != null) upstream.location = '/assets/a.mp4?sig=2';
        final headers = sequential ? <String, String>{} : _range(16, 31);
        final first = await _get(uri, headers: headers);
        expect(first.status, sequential ? 200 : 206);
        upstream.bytes.fillRange(16, upstream.bytes.length, 0xee);
        if (change == 'total length') {
          upstream.totalOverride = _mp4.length + 1;
        } else if (change == 'resource path') {
          upstream.location = '/assets/b.mp4?sig=3';
        } else {
          upstream.etag = '"v2"';
        }
        final rejected = await _get(uri, headers: headers);
        expect(rejected.status, 502);
        expect(utf8.decode(rejected.body), StreamRangeLeaseError.entityChanged.safeMessage);
        expect(lease.isReleased, isTrue);
        expect(lease.validatedStrongEtag, isNull);
        expect(() => lease.uri, throwsStateError);
        await lease.release();
      });
    }

    test('probe retries without Origin while preserving Referer on 403', () async {
      final upstream = await _startUpstream();
      upstream.rejectOriginRequireReferer = true;
      final started = await _startLease(
        upstream,
        headers: const <String, String>{
          'Referer': 'https://origin.example/watch',
          'Origin': 'https://origin.example',
        },
      );
      expect(upstream.requests, hasLength(2));
      expect(upstream.requests[0].headers['origin'], 'https://origin.example');
      expect(
        upstream.requests[0].headers['referer'],
        'https://origin.example/watch',
      );
      expect(upstream.requests[1].headers.containsKey('origin'), isFalse);
      expect(
        upstream.requests[1].headers['referer'],
        'https://origin.example/watch',
      );

      final response = await _get(
        started.lease.uri,
        headers: _range(0, 15),
      );
      expect(response.status, 206);
      expect(response.body, orderedEquals(_mp4.sublist(0, 16)));
      expect(upstream.requests.last.headers.containsKey('origin'), isFalse);
      expect(
        upstream.requests.last.headers['referer'],
        'https://origin.example/watch',
      );
    });

    test('forwards sanitized Cookie on same-origin range requests and drops unsafe Cookie', () async {
      const cookieValue = 'sid=mp4_secret_789; path_ok=1';
      final upstream = await _startUpstream();
      final started = await _startLease(
        upstream,
        headers: const <String, String>{
          'Cookie': cookieValue,
          'Referer': 'https://origin.example/watch',
        },
      );
      expect(upstream.requests, isNotEmpty);
      expect(upstream.requests.first.headers['cookie'], cookieValue);

      final response = await _get(
        started.lease.uri,
        headers: _range(0, 15),
      );
      expect(response.status, 206);
      expect(response.body, orderedEquals(_mp4.sublist(0, 16)));
      expect(upstream.requests.last.headers['cookie'], cookieValue);

      final unsafeUpstream = await _startUpstream();
      await expectLater(
        _startLease(
          unsafeUpstream,
          headers: const <String, String>{
            'Cookie': 'sid=bad\r\nX-Inject: 1',
            'Referer': 'https://origin.example/watch',
          },
        ),
        throwsA(
          isA<StreamRangeLeaseException>().having(
            (error) => error.reason,
            'reason',
            StreamRangeLeaseError.blockedHeader,
          ),
        ),
      );
      expect(unsafeUpstream.calls, 0);
    });

    test('StreamTransport strips Cookie on cross-origin redirect while preserving same-origin Cookie', () async {
      const cookieValue = 'sid=redirect_mem_only';
      String? originCookie;
      String? targetCookie;
      String? targetReferer;

      final targetServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => targetServer.close(force: true));
      targetServer.listen((request) async {
        targetCookie = request.headers.value(HttpHeaders.cookieHeader);
        targetReferer = request.headers.value(HttpHeaders.refererHeader);
        request.response.headers.contentType = ContentType('video', 'mp4');
        request.response.add(_mp4);
        await request.response.close();
      });

      final originServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => originServer.close(force: true));
      originServer.listen((request) async {
        originCookie = request.headers.value(HttpHeaders.cookieHeader);
        request.response.statusCode = HttpStatus.found;
        request.response.headers.set(
          HttpHeaders.locationHeader,
          'http://127.0.0.1:${targetServer.port}/cdn/video.mp4',
        );
        await request.response.close();
      });

      final transport = StreamTransport(
        allowedHosts: const <String>{},
        addressPolicy: _loopbackPolicy,
        hostPolicy: StreamTransportHostPolicy.publicHttpsMediaOnly,
        timeout: const Duration(seconds: 4),
        maxResponseBytes: 1024 * 1024,
        maxConcurrentRequests: 4,
        minimumRequestInterval: Duration.zero,
      );
      addTearDown(transport.close);

      final result = await transport.get(
        Uri.parse('http://127.0.0.1:${originServer.port}/watch/video.mp4'),
        headers: const <String, String>{
          'Cookie': cookieValue,
          'Referer': 'https://origin.example/watch',
        },
      );
      expect(result.ok, isTrue);
      expect(originCookie, cookieValue);
      expect(targetCookie, isNull);
      expect(targetReferer, 'https://origin.example/watch');
    });

    test('accepts Matroska/WebM EBML and FLV container magic bytes and rejects HTML', () async {
      final ebmlBytes = <int>[
        0x1A, 0x45, 0xDF, 0xA3, 0x9F, 0x42, 0x86, 0x81,
        0x01, 0x42, 0xF7, 0x81, 0x01, 0x42, 0xF2, 0x81,
        0x04, 0x42, 0xF3, 0x81, 0x08, 0x42, 0x82, 0x84,
        0x77, 0x65, 0x62, 0x6D, 0x00, 0x01, 0x02, 0x03,
      ];
      final ebmlUpstream = await _startUpstream(initialBytes: ebmlBytes);
      ebmlUpstream.contentType = 'video/x-matroska';
      final ebmlStarted = await _startLease(ebmlUpstream);
      final ebmlResp = await _get(
        ebmlStarted.lease.uri,
        headers: _range(0, 15),
      );
      expect(ebmlResp.status, 206);
      expect(ebmlResp.body, orderedEquals(ebmlBytes.sublist(0, 16)));

      final flvBytes = <int>[
        0x46, 0x4C, 0x56, 0x01, 0x05, 0x00, 0x00, 0x00,
        0x09, 0x00, 0x00, 0x00, 0x00, 0x11, 0x22, 0x33,
        0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xAA, 0xBB,
      ];
      final flvUpstream = await _startUpstream(initialBytes: flvBytes);
      flvUpstream.contentType = 'application/octet-stream';
      final flvStarted = await _startLease(flvUpstream);
      final flvResp = await _get(
        flvStarted.lease.uri,
        headers: _range(0, 15),
      );
      expect(flvResp.status, 206);
      expect(flvResp.body, orderedEquals(flvBytes.sublist(0, 16)));

      final htmlUpstream = await _startUpstream(
        initialBytes: utf8.encode('<html><body>not a video stream</body></html>'),
      );
      htmlUpstream.contentType = 'application/octet-stream';
      await expectLater(
        _startLease(htmlUpstream),
        throwsA(
          isA<StreamRangeLeaseException>().having(
            (error) => error.reason,
            'reason',
            StreamRangeLeaseError.unsupportedMedia,
          ),
        ),
      );
    });

    test('serves detected video/x-matroska MIME for octet-stream EBML without entityChanged on follow-up range', () async {
      final ebmlBytes = <int>[
        0x1A, 0x45, 0xDF, 0xA3, 0x9F, 0x42, 0x86, 0x81,
        0x01, 0x42, 0xF7, 0x81, 0x01, 0x42, 0xF2, 0x81,
        0x04, 0x42, 0xF3, 0x81, 0x08, 0x42, 0x82, 0x84,
        0x77, 0x65, 0x62, 0x6D, 0x00, 0x01, 0x02, 0x03,
      ];
      final upstream = await _startUpstream(initialBytes: ebmlBytes);
      upstream.contentType = 'application/octet-stream';
      final started = await _startLease(upstream);

      final firstResp = await _get(
        started.lease.uri,
        headers: _range(0, 15),
      );
      expect(firstResp.status, 206);
      expect(firstResp.headers['content-type'], 'video/x-matroska');
      expect(firstResp.body, orderedEquals(ebmlBytes.sublist(0, 16)));

      final followUpResp = await _get(
        started.lease.uri,
        headers: _range(16, 31),
      );
      expect(followUpResp.status, 206);
      expect(followUpResp.headers['content-type'], 'video/x-matroska');
      expect(followUpResp.body, orderedEquals(ebmlBytes.sublist(16, 32)));
    });
  });
}
