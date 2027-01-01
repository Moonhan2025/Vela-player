import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_cdn_header_policy_cache.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_media_lease.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';

const _loopbackPolicy = StreamAddressPolicy.isolatedLoopbackForTesting(
  allowInsecureHttp: true,
);

const _masterPlaylist =
    '#EXTM3U\n'
    '#EXT-X-VERSION:3\n'
    '#EXT-X-STREAM-INF:BANDWIDTH=1000\n'
    'media.m3u8\n';

const _mediaPlaylist =
    '#EXTM3U\n'
    '#EXT-X-VERSION:3\n'
    '#EXT-X-TARGETDURATION:1\n'
    '#EXT-X-PLAYLIST-TYPE:VOD\n'
    '#EXTINF:1.0,\n'
    'seg0.ts\n'
    '#EXTINF:1.0,\n'
    'seg1.ts\n'
    '#EXT-X-ENDLIST\n';

StreamTransport _loopback(
  Set<String> hosts, {
  Duration timeout = const Duration(seconds: 4),
  int maxResponseBytes = 1024 * 1024,
  int maxConcurrentRequests = 4,
}) => StreamTransport(
  allowedHosts: hosts,
  addressPolicy: _loopbackPolicy,
  timeout: timeout,
  maxResponseBytes: maxResponseBytes,
  maxConcurrentRequests: maxConcurrentRequests,
  minimumRequestInterval: Duration.zero,
);

Future<HttpServer> _serve(
  FutureOr<void> Function(HttpRequest request) handler,
) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) async {
    try {
      await handler(request);
    } catch (_) {
      try {
        await request.response.close();
      } catch (_) {}
    }
  });
  addTearDown(() => server.close(force: true));
  return server;
}

Uri _url(HttpServer server, String path) =>
    Uri.parse('http://127.0.0.1:${server.port}$path');

class _LocalResponse {
  const _LocalResponse(this.status, this.headers, this.bytes);
  final int status;
  final HttpHeaders headers;
  final List<int> bytes;
  String get text => utf8.decode(bytes, allowMalformed: true);
}

Future<_LocalResponse> _local(
  Uri uri, {
  String method = 'GET',
  Map<String, String> headers = const <String, String>{},
}) async {
  final client = HttpClient()
    ..findProxy = ((_) => 'DIRECT')
    ..autoUncompress = false;
  try {
    final request = await client.openUrl(method, uri);
    headers.forEach(request.headers.set);
    final response = await request.close();
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response) {
      builder.add(chunk);
    }
    return _LocalResponse(response.statusCode, response.headers, builder.takeBytes());
  } finally {
    client.close(force: true);
  }
}

Future<int> _rawStatus(String requestText, int port) async {
  final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
  try {
    socket.write(requestText);
    await socket.flush();
    final bytes = <int>[];
    await for (final chunk in socket) {
      bytes.addAll(chunk);
    }
    final raw = utf8.decode(bytes, allowMalformed: true);
    final first = raw.split('\r\n').first;
    return int.parse(first.split(' ')[1]);
  } finally {
    socket.destroy();
  }
}

void main() {
  setUp(StreamCdnHeaderPolicyCache.shared.clear);
  HttpOverrides.global = null;

  test('F1 first HLS segment is served while second prefetch is stalled', () async {
    final second = Completer<void>();
    final gate = Completer<void>();
    addTearDown(() { if (!gate.isCompleted) gate.complete(); });
    final upstream = await _serve((request) async {
      if (request.uri.path.endsWith('.m3u8')) {
        request.response.headers.contentType = ContentType('application', 'vnd.apple.mpegurl');
        request.response.write(_mediaPlaylist);
      } else {
        if (request.uri.path.endsWith('seg1.ts')) {
          second.complete();
          await gate.future;
        }
        request.response.headers.contentType = ContentType('video', 'mp2t');
        request.response.add([10, 11, 12]);
      }
      await request.response.close();
    });
    final transport = _loopback({'127.0.0.1'});
    addTearDown(transport.close);
    final lease = await StreamMediaLease.start(
      transport: transport,
      sourceUri: _url(upstream, '/media.m3u8'),
    );
    addTearDown(lease.release);
    await second.future.timeout(const Duration(seconds: 2));
    final media = await _local(lease.manifestUri);
    final url = const LineSplitter().convert(media.text).firstWhere((s) => s.startsWith('http'));
    final first = await _local(Uri.parse(url)).timeout(const Duration(seconds: 2));
    expect(first.bytes, [10, 11, 12]);
    gate.complete();
  });

  test('relative master to media to ts works with Range and HEAD', () async {
    final seg0 = Uint8List.fromList(List<int>.generate(10, (i) => i));
    final seg1 = Uint8List.fromList(List<int>.generate(10, (i) => i + 10));
    final upstreamHits = <String>[];
    final authSeen = <String?>[];
    var sawLocalOnlyHeader = false;
    final upstream = await _serve((request) async {
      final path = request.uri.path;
      upstreamHits.add(path);
      authSeen.add(request.headers.value(HttpHeaders.authorizationHeader));
      if (request.headers.value('x-forwarded-test') != null) {
        sawLocalOnlyHeader = true;
      }
      if (path == '/hls/master.m3u8') {
        request.response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
        );
        request.response.write(_masterPlaylist);
      } else if (path == '/hls/media.m3u8') {
        request.response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
        );
        request.response.write(_mediaPlaylist);
      } else if (path == '/hls/seg0.ts') {
        request.response.headers.contentType = ContentType('video', 'mp2t');
        request.response.add(seg0);
      } else if (path == '/hls/seg1.ts') {
        request.response.headers.contentType = ContentType('video', 'mp2t');
        request.response.add(seg1);
      } else {
        request.response.statusCode = 404;
      }
      await request.response.close();
    });
    final transport = _loopback({'127.0.0.1'});
    addTearDown(transport.close);
    final lease = await StreamMediaLease.start(
      transport: transport,
      sourceUri: _url(upstream, '/hls/master.m3u8'),
      headers: const {HttpHeaders.authorizationHeader: 'Bearer lease-secret-token'},
      prefetchInitialSegments: false,
    );
    addTearDown(lease.release);

    expect(upstreamHits, ['/hls/master.m3u8', '/hls/media.m3u8']);
    expect(authSeen, everyElement('Bearer lease-secret-token'));
    expect(lease.manifestUri.host, '127.0.0.1');
    expect(lease.manifestUri.port, lease.port);
    expect(lease.manifestUri.hasQuery, isFalse);
    expect(lease.manifestUri.pathSegments, hasLength(2));
    expect(lease.manifestUri.pathSegments[1].contains('master'), isFalse);

    final master = await _local(lease.manifestUri);
    expect(master.status, 200);
    expect(master.headers.value(HttpHeaders.contentTypeHeader), startsWith(_hlsContentTypePrefix));
    expect(master.headers.value('accept-ranges'), 'bytes');
    expect(master.headers.value('x-content-type-options'), 'nosniff');
    expect(master.headers.value(HttpHeaders.cacheControlHeader), 'no-store');
    expect(master.text.contains('/hls/'), isFalse);
    expect(master.text.contains(':${upstream.port}'), isFalse);
    expect(master.text.contains('seg0'), isFalse);
    final mediaLine = master.text
        .split('\n')
        .map((line) => line.trim())
        .firstWhere((line) => line.isNotEmpty && !line.startsWith('#'));
    final mediaUri = Uri.parse(mediaLine);
    expect(mediaUri.host, '127.0.0.1');
    expect(mediaUri.port, lease.port);
    expect(mediaUri.hasQuery, isFalse);
    expect(mediaUri.pathSegments, hasLength(2));

    final media = await _local(mediaUri);
    expect(media.status, 200);
    expect(media.headers.value(HttpHeaders.contentTypeHeader), startsWith(_hlsContentTypePrefix));
    expect(media.text.contains('/hls/'), isFalse);
    expect(media.text.contains('seg0.ts'), isFalse);
    expect(upstreamHits.where((path) => path.endsWith('.ts')), isEmpty);
    final segmentLines = media.text
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty && !line.startsWith('#'))
        .toList();
    expect(segmentLines, hasLength(2));
    final segmentUris = segmentLines.map(Uri.parse).toList();
    for (final uri in segmentUris) {
      expect(uri.host, '127.0.0.1');
      expect(uri.port, lease.port);
      expect(uri.hasQuery, isFalse);
      expect(uri.pathSegments, hasLength(2));
      expect(uri.pathSegments[0], lease.manifestUri.pathSegments[0]);
    }
    expect(segmentUris[0], isNot(segmentUris[1]));

    final partial = await _local(
      segmentUris[0],
      headers: const {'range': 'bytes=0-3', 'x-forwarded-test': 'local-only'},
    );
    expect(partial.status, 206);
    expect(partial.bytes, [0, 1, 2, 3]);
    expect(partial.headers.value('content-range'), 'bytes 0-3/10');
    expect(partial.headers.value(HttpHeaders.contentTypeHeader), 'video/mp2t');
    expect(upstreamHits.where((path) => path == '/hls/seg0.ts'), hasLength(1));
    expect(sawLocalOnlyHeader, isFalse);

    final cached = await _local(segmentUris[0]);
    expect(cached.status, 200);
    expect(cached.bytes, seg0.toList());
    expect(upstreamHits.where((path) => path == '/hls/seg0.ts'), hasLength(1));

    final suffix = await _local(
      segmentUris[0],
      headers: const {'range': 'bytes=-4'},
    );
    expect(suffix.status, 206);
    expect(suffix.bytes, [6, 7, 8, 9]);
    expect(suffix.headers.value('content-range'), 'bytes 6-9/10');

    final openEnd = await _local(
      segmentUris[0],
      headers: const {'range': 'bytes=5-'},
    );
    expect(openEnd.status, 206);
    expect(openEnd.bytes, [5, 6, 7, 8, 9]);
    expect(openEnd.headers.value('content-range'), 'bytes 5-9/10');

    final head = await _local(segmentUris[1], method: 'HEAD');
    expect(head.status, 200);
    expect(head.bytes, isEmpty);
    expect(head.headers.value(HttpHeaders.contentLengthHeader), '10');
    expect(upstreamHits.where((path) => path == '/hls/seg1.ts'), hasLength(1));

    final headPartial = await _local(
      segmentUris[1],
      method: 'HEAD',
      headers: const {'range': 'bytes=0-1'},
    );
    expect(headPartial.status, 206);
    expect(headPartial.bytes, isEmpty);
    expect(headPartial.headers.value('content-range'), 'bytes 0-1/10');
    expect(headPartial.headers.value(HttpHeaders.contentLengthHeader), '2');
  });

  test('strict Host, Origin, method, query and exact session path checks', () async {
    final upstream = await _serve((request) async {
      final path = request.uri.path;
      if (path == '/hls/media.m3u8') {
        request.response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
        );
        request.response.write(_mediaPlaylist);
      } else if (path == '/hls/seg0.ts' || path == '/hls/seg1.ts') {
        request.response.headers.contentType = ContentType('video', 'mp2t');
        request.response.add([1, 2, 3]);
      } else {
        request.response.statusCode = 404;
      }
      await request.response.close();
    });
    final transport = _loopback({'127.0.0.1'});
    addTearDown(transport.close);
    final lease = await StreamMediaLease.start(
      transport: transport,
      sourceUri: _url(upstream, '/hls/media.m3u8'),
    );
    addTearDown(lease.release);
    final path = lease.manifestUri.path;
    final host = '127.0.0.1:${lease.port}';
    final session = lease.manifestUri.pathSegments[0];
    final entryToken = lease.manifestUri.pathSegments[1];
    expect(session, matches(RegExp(r'^[A-Za-z0-9_-]{40,}$')));
    expect(entryToken, matches(RegExp(r'^[A-Za-z0-9_-]{20,}$')));

    Future<int> raw(
      String method,
      String target, {
      String hostHeader = '',
      String extra = '',
    }) {
      final hostLine = hostHeader.isEmpty ? 'Host: $host' : 'Host: $hostHeader';
      return _rawStatus(
        '$method $target HTTP/1.1\r\n'
        '$hostLine\r\n'
        'Connection: close\r\n'
        '$extra'
        '\r\n',
        lease.port,
      );
    }

    expect(await raw('GET', path, hostHeader: 'localhost:${lease.port}'), 403);
    expect(await raw('GET', path, hostHeader: '127.0.0.1:${lease.port + 1}'), 403);
    expect(await raw('GET', path, extra: 'Origin: http://evil.example\r\n'), 403);
    expect(
      await raw('GET', path, extra: 'Origin: http://$host\r\n'),
      200,
    );
    expect(await raw('POST', path, extra: 'Content-Length: 0\r\n'), 405);
    expect(await raw('PUT', path, extra: 'Content-Length: 0\r\n'), 405);
    expect(await raw('GET', '$path?url=http://evil.example'), 400);
    expect(await raw('GET', '/$session/unknown-token-0123456789'), 404);
    expect(
      await raw('GET', '/${'A' * 43}/$entryToken'),
      404,
    );
    expect(await raw('GET', '/%2e%2e/$entryToken'), isIn([400, 404]));
    expect(await raw('GET', path, extra: 'Range: bytes=abc\r\n'), 416);
    expect(await raw('GET', path, extra: 'Range: bytes=0-1,2-3\r\n'), 416);
  });

  test('allows AES-128 keys and rejects unsupported encryption, cross-origin and renditions', () async {
    final other = await _serve((request) async {
      request.response.statusCode = 404;
      await request.response.close();
    });
    final keyBytes = List<int>.generate(16, (index) => index + 1);
    final source = await _serve((request) async {
      final path = request.uri.path;
      request.response.headers.contentType = ContentType(
        'application',
        'vnd.apple.mpegurl',
      );
      if (path == '/enc/media.m3u8') {
        request.response.write(
          '#EXTM3U\n'
          '#EXT-X-TARGETDURATION:1\n'
          '#EXT-X-PLAYLIST-TYPE:VOD\n'
          '#EXT-X-KEY:METHOD=AES-128,URI="k.key",IV=0x00000000000000000000000000000001\n'
          '#EXTINF:1.0,\nseg.ts\n'
          '#EXT-X-ENDLIST\n',
        );
      } else if (path == '/enc/k.key') {
        request.response.headers.contentType = ContentType(
          'application',
          'octet-stream',
        );
        request.response.add(keyBytes);
      } else if (path == '/enc/seg.ts') {
        request.response.headers.contentType = ContentType('video', 'mp2t');
        request.response.add([9, 8, 7]);
      } else if (path == '/sample/media.m3u8') {
        request.response.write(
          '#EXTM3U\n'
          '#EXT-X-TARGETDURATION:1\n'
          '#EXT-X-KEY:METHOD=SAMPLE-AES,URI="k.key"\n'
          '#EXTINF:1.0,\nseg.ts\n'
          '#EXT-X-ENDLIST\n',
        );
      } else if (path == '/cross/media.m3u8') {
        request.response.write(
          '#EXTM3U\n'
          '#EXT-X-TARGETDURATION:1\n'
          '#EXTINF:1.0,\n'
          'http://127.0.0.1:${other.port}/seg.ts\n'
          '#EXT-X-ENDLIST\n',
        );
      } else if (path == '/rendition/master.m3u8') {
        request.response.write(
          '#EXTM3U\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="Japanese",LANGUAGE="ja",DEFAULT=YES,AUTOSELECT=YES,URI="audio.m3u8"\n'
          '#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="Chinese",LANGUAGE="zh",DEFAULT=YES,AUTOSELECT=YES,URI="sub.m3u8"\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=100,AUDIO="aud",SUBTITLES="subs"\n'
          'media.m3u8\n',
        );
      } else if (path == '/rendition/audio.m3u8') {
        request.response.write(
          '#EXTM3U\n'
          '#EXT-X-TARGETDURATION:1\n'
          '#EXTINF:1.0,\n'
          'audio0.aac\n'
          '#EXT-X-ENDLIST\n',
        );
      } else if (path == '/rendition/audio0.aac') {
        request.response.headers.contentType = ContentType('audio', 'aac');
        request.response.add([0xaa, 0xbb, 0xcc]);
      } else if (path == '/rendition/sub.m3u8') {
        request.response.write(
          '#EXTM3U\n'
          '#EXT-X-TARGETDURATION:1\n'
          '#EXTINF:1.0,\n'
          'sub0.vtt\n'
          '#EXT-X-ENDLIST\n',
        );
      } else if (path == '/rendition/sub0.vtt') {
        request.response.headers.set('content-type', 'text/vtt');
        request.response.write('WEBVTT\n\n00:00:00.000 --> 00:00:01.000\nsubtitle');
      } else if (path == '/rendition/media.m3u8') {
        request.response.write(_mediaPlaylist);
      } else if (path == '/html/master.m3u8') {
        request.response.headers.contentType = ContentType.html;
        request.response.write('<html></html>');
      } else if (path == '/invalidUri/media.m3u8') {
        request.response.write(
          '#EXTM3U\n'
          '#EXT-X-TARGETDURATION:1\n'
          '#EXTINF:1.0,\n'
          'seg%2e%2e/other.ts\n'
          '#EXT-X-ENDLIST\n',
        );
      } else {
        request.response.statusCode = 404;
      }
      await request.response.close();
    });
    final transport = _loopback({'127.0.0.1'});
    addTearDown(transport.close);

    final encrypted = await StreamMediaLease.start(
      transport: transport,
      sourceUri: _url(source, '/enc/media.m3u8'),
    );
    addTearDown(encrypted.release);
    final encryptedMedia = await _local(encrypted.manifestUri);
    expect(encryptedMedia.status, 200);
    final keyLine = encryptedMedia.text
        .split('\n')
        .firstWhere((line) => line.startsWith('#EXT-X-KEY:'));
    expect(keyLine, contains('METHOD=AES-128'));
    expect(keyLine, contains('IV=0x00000000000000000000000000000001'));
    expect(keyLine, isNot(contains('k.key')));
    final keyUri = Uri.parse(
      RegExp(r'URI="([^"]+)"').firstMatch(keyLine)!.group(1)!,
    );
    expect(keyUri.host, '127.0.0.1');
    expect(keyUri.port, encrypted.port);
    expect(keyUri.hasQuery, isFalse);
    final fetchedKey = await _local(keyUri);
    expect(fetchedKey.status, 200);
    expect(fetchedKey.bytes, keyBytes);
    await expectLater(
      StreamMediaLease.start(
        transport: transport,
        sourceUri: _url(source, '/sample/media.m3u8'),
      ),
      throwsA(
        isA<StreamMediaLeaseException>().having(
          (error) => error.error,
          'error',
          StreamMediaLeaseError.unsupportedEncryption,
        ),
      ),
    );
    await expectLater(
      StreamMediaLease.start(
        transport: transport,
        sourceUri: _url(source, '/cross/media.m3u8'),
      ),
      throwsA(
        isA<StreamMediaLeaseException>().having(
          (error) => error.error,
          'error',
          StreamMediaLeaseError.crossOriginReference,
        ),
      ),
    );
    final rendition = await StreamMediaLease.start(
      transport: transport,
      sourceUri: _url(source, '/rendition/master.m3u8'),
    );
    addTearDown(rendition.release);
    final renditionMaster = await _local(rendition.manifestUri);
    expect(renditionMaster.status, 200);
    expect(renditionMaster.text, contains('#EXT-X-MEDIA:TYPE=AUDIO'));
    expect(renditionMaster.text, contains('GROUP-ID="aud"'));
    expect(renditionMaster.text, contains('NAME="Japanese"'));
    expect(renditionMaster.text, contains('DEFAULT=YES'));
    expect(renditionMaster.text, contains('#EXT-X-MEDIA:TYPE=SUBTITLES'));
    expect(renditionMaster.text, contains('GROUP-ID="subs"'));
    expect(renditionMaster.text, contains('NAME="Chinese"'));
    expect(renditionMaster.text, contains(',AUDIO="aud"'));
    expect(renditionMaster.text, contains(',SUBTITLES="subs"'));
    expect(renditionMaster.text, isNot(contains('audio.m3u8')));
    expect(renditionMaster.text, isNot(contains('sub.m3u8')));
    final renditionLines = renditionMaster.text
        .split('\n')
        .where((line) => line.startsWith('#EXT-X-MEDIA:'))
        .toList();
    expect(renditionLines, hasLength(2));
    for (final line in renditionLines) {
      final uri = Uri.parse(
        RegExp(r'URI="([^"]+)"').firstMatch(line)!.group(1)!,
      );
      expect(uri.host, '127.0.0.1');
      expect(uri.port, rendition.port);
      expect(uri.hasQuery, isFalse);
    }
    final audioUri = Uri.parse(
      RegExp(r'URI="([^"]+)"')
          .firstMatch(renditionLines[0])!
          .group(1)!,
    );
    final audioPlaylist = await _local(audioUri);
    expect(audioPlaylist.status, 200);
    expect(audioPlaylist.headers.value('content-type'), startsWith(_hlsContentTypePrefix));
    expect(audioPlaylist.text.contains('audio0.aac'), isFalse);
    final audioSegUri = Uri.parse(
      audioPlaylist.text
          .split('\n')
          .map((line) => line.trim())
          .firstWhere((line) => line.isNotEmpty && !line.startsWith('#')),
    );
    final audioSeg = await _local(audioSegUri);
    expect(audioSeg.status, 200);
    expect(audioSeg.bytes, [0xaa, 0xbb, 0xcc]);
    final subUri = Uri.parse(
      RegExp(r'URI="([^"]+)"')
          .firstMatch(renditionLines[1])!
          .group(1)!,
    );
    final subPlaylist = await _local(subUri);
    expect(subPlaylist.status, 200);
    expect(subPlaylist.text.contains('sub0.vtt'), isFalse);
    final subSegUri = Uri.parse(
      subPlaylist.text
          .split('\n')
          .map((line) => line.trim())
          .firstWhere((line) => line.isNotEmpty && !line.startsWith('#')),
    );
    final subSeg = await _local(subSegUri);
    expect(subSeg.status, 200);
    expect(subSeg.text, contains('WEBVTT'));

    await expectLater(
      StreamMediaLease.start(
        transport: transport,
        sourceUri: _url(source, '/html/master.m3u8'),
      ),
      throwsA(
        isA<StreamMediaLeaseException>()
            .having(
              (error) => error.error,
              'error',
              StreamMediaLeaseError.sourceRejected,
            )
            .having(
              (error) => error.detailCode,
              'detailCode',
              'playlist:contentTypeNotAllowed',
            ),
      ),
    );
    await expectLater(
      StreamMediaLease.start(
        transport: transport,
        sourceUri: _url(source, '/missing/master.m3u8'),
      ),
      throwsA(
        isA<StreamMediaLeaseException>()
            .having(
              (error) => error.error,
              'error',
              StreamMediaLeaseError.upstreamFailed,
            )
            .having(
              (error) => error.detailCode,
              'detailCode',
              'http:404',
            ),
      ),
    );
    await expectLater(
      StreamMediaLease.start(
        transport: transport,
        sourceUri: _url(source, '/invalidUri/media.m3u8'),
      ),
      throwsA(
        isA<StreamMediaLeaseException>()
            .having(
              (error) => error.error,
              'error',
              StreamMediaLeaseError.sourceRejected,
            )
            .having(
              (error) => error.detailCode,
              'detailCode',
              'playlist:invalidUri:traversal',
            ),
      ),
    );
  });

  test('rejects unsafe upstream resource content type, size and errors', () async {
    var mode = 'html';
    final upstream = await _serve((request) async {
      final path = request.uri.path;
      if (path == '/hls/media.m3u8') {
        request.response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
        );
        request.response.write(
          '#EXTM3U\n'
          '#EXT-X-TARGETDURATION:1\n'
          '#EXTINF:1.0,\nseg0.ts\n'
          '#EXT-X-ENDLIST\n',
        );
      } else if (path == '/hls/seg0.ts') {
        if (mode == 'html') {
          request.response.headers.contentType = ContentType.html;
          request.response.write('<html>secret</html>');
        } else if (mode == 'large') {
          request.response.headers.contentType = ContentType('video', 'mp2t');
          request.response.add(List<int>.filled(64, 7));
        } else if (mode == 'missing') {
          request.response.statusCode = 404;
        } else if (mode == 'slow') {
          await Future<void>.delayed(const Duration(milliseconds: 200));
          request.response.headers.contentType = ContentType('video', 'mp2t');
          request.response.add([1, 2]);
        }
      } else {
        request.response.statusCode = 404;
      }
      await request.response.close();
    });
    final transport = _loopback(
      {'127.0.0.1'},
      timeout: const Duration(milliseconds: 40),
    );
    addTearDown(transport.close);

    Future<_LocalResponse> fetchSegment({
      required String currentMode,
      int maxResourceBytes = 1024,
    }) async {
      mode = currentMode;
      final lease = await StreamMediaLease.start(
        transport: transport,
        sourceUri: _url(upstream, '/hls/media.m3u8'),
        maxResourceBytes: maxResourceBytes,
      );
      try {
        final media = await _local(lease.manifestUri);
        final segmentUri = Uri.parse(
          media.text
              .split('\n')
              .map((line) => line.trim())
              .firstWhere((line) => line.isNotEmpty && !line.startsWith('#')),
        );
        return await _local(segmentUri);
      } finally {
        await lease.release();
      }
    }

    final html = await fetchSegment(currentMode: 'html');
    expect(html.status, 502);
    expect(html.text.contains('secret'), isFalse);

    final large = await fetchSegment(currentMode: 'large', maxResourceBytes: 4);
    expect(large.status, 502);

    final missing = await fetchSegment(currentMode: 'missing');
    expect(missing.status, 502);

    final slow = await fetchSegment(currentMode: 'slow');
    expect(slow.status, 504);
  });

  test('unwraps MPEG-TS payload from disguised image segments', () async {
    final ts = List<int>.filled(376 + 188 + 64, 0x22);
    ts[0] = 0x47;
    ts[188] = 0x47;
    ts[376] = 0x47;
    final prefix = <int>[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a];
    final wrapped = <int>[...prefix, ...List<int>.filled(40, 0x11), ...ts];
    final upstream = await _serve((request) async {
      if (request.uri.path == '/hls/media.m3u8') {
        request.response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
        );
        request.response.write(
          '#EXTM3U\n'
          '#EXT-X-TARGETDURATION:1\n'
          '#EXTINF:1.0,\nseg0.png\n'
          '#EXT-X-ENDLIST\n',
        );
      } else if (request.uri.path == '/hls/seg0.png') {
        request.response.headers.contentType = ContentType('image', 'png');
        request.response.add(wrapped);
      } else {
        request.response.statusCode = 404;
      }
      await request.response.close();
    });
    final transport = _loopback({'127.0.0.1'});
    addTearDown(transport.close);
    final lease = await StreamMediaLease.start(
      transport: transport,
      sourceUri: _url(upstream, '/hls/media.m3u8'),
    );
    addTearDown(lease.release);
    final media = await _local(lease.manifestUri);
    final segmentUri = Uri.parse(
      media.text
          .split('\n')
          .map((line) => line.trim())
          .firstWhere((line) => line.isNotEmpty && !line.startsWith('#')),
    );
    final segment = await _local(segmentUri);
    expect(segment.status, 200);
    expect(segment.headers.contentType?.mimeType, 'video/mp2t');
    expect(segment.bytes.length, ts.length);
    expect(segment.bytes.sublist(0, 3), <int>[0x47, 0x22, 0x22]);
  });

  test('passes through non-HTML binary segments and rejects HTML error pages', () async {
    const png = <int>[
      0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
      0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
      0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
      0x08, 0x06, 0x00, 0x00, 0x00, 0x1f, 0x15, 0xc4,
      0x89, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4e,
      0x44, 0xae, 0x42, 0x60, 0x82,
    ];
    var mode = 'png';
    final upstream = await _serve((request) async {
      if (request.uri.path == '/hls/media.m3u8') {
        request.response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
        );
        request.response.write(
          '#EXTM3U\n'
          '#EXT-X-TARGETDURATION:1\n'
          '#EXTINF:1.0,\nseg0\n'
          '#EXT-X-ENDLIST\n',
        );
      } else if (request.uri.path == '/hls/seg0') {
        if (mode == 'png') {
          request.response.headers.contentType = ContentType('image', 'png');
          request.response.add(png);
        } else if (mode == 'custom') {
          request.response.headers.set('content-type', 'application/x-custom');
          request.response.add(const <int>[1, 2, 3, 4]);
        } else {
          request.response.headers.contentType = ContentType.html;
          request.response.write('<html><body>error page</body></html>');
        }
      } else {
        request.response.statusCode = 404;
      }
      await request.response.close();
    });
    final transport = _loopback({'127.0.0.1'});
    addTearDown(transport.close);
    Future<_LocalResponse> fetchSegment(String currentMode) async {
      mode = currentMode;
      final lease = await StreamMediaLease.start(
        transport: transport,
        sourceUri: _url(upstream, '/hls/media.m3u8'),
      );
      try {
        final media = await _local(lease.manifestUri);
        final segmentUri = Uri.parse(
          media.text
              .split('\n')
              .map((line) => line.trim())
              .firstWhere((line) => line.isNotEmpty && !line.startsWith('#')),
        );
        return await _local(segmentUri);
      } finally {
        await lease.release();
      }
    }

    final pngResponse = await fetchSegment('png');
    expect(pngResponse.status, 200);
    expect(pngResponse.headers.contentType?.mimeType, 'image/png');
    expect(pngResponse.bytes, png);
    final customResponse = await fetchSegment('custom');
    expect(customResponse.status, 200);
    expect(customResponse.headers.contentType?.mimeType, 'application/x-custom');
    expect(customResponse.bytes, [1, 2, 3, 4]);
    final htmlResponse = await fetchSegment('html');
    expect(htmlResponse.status, 502);
    expect(htmlResponse.text.contains('error page'), isFalse);
  });

  test('scopes referer headers to same-origin HLS resources', () {
    const headers = <String, String>{
      'Referer': 'https://page.example/watch',
      'User-Agent': 'VelaFixture/1.0',
      'Origin': 'https://page.example',
    };
    final same = StreamMediaLease.headersForResource(
      headers,
      mediaOrigin: 'https://media.example',
      resourceUri: Uri.parse('https://media.example/seg0.ts'),
    );
    expect(same['Referer'], 'https://page.example/watch');
    expect(same['Origin'], 'https://page.example');
    final cross = StreamMediaLease.headersForResource(
      headers,
      mediaOrigin: 'https://media.example',
      resourceUri: Uri.parse('https://cdn.example/seg0.png'),
    );
    expect(cross.containsKey('Referer'), isFalse);
    expect(cross['User-Agent'], 'VelaFixture/1.0');
    expect(cross['Origin'], 'https://page.example');
  });

  test('public media policy allows http non-443 cross-host HLS and Origin', () async {
    final originHeaders = <String, String>{};
    final segmentHeaders = <String, String>{};
    final upstream = await _serve((request) async {
      final path = request.uri.path;
      final host = request.requestedUri.host;
      if (host == 'media.example.test' &&
          path == '/hls/media.m3u8') {
        request.headers.forEach((name, values) {
          originHeaders[name.toLowerCase()] = values.join(', ');
        });
        request.response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
        );
        request.response.write(
          '#EXTM3U\n'
          '#EXT-X-TARGETDURATION:1\n'
          '#EXT-X-PLAYLIST-TYPE:VOD\n'
          '#EXTINF:1.0,\n'
          'http://segments.example.test:${request.requestedUri.port}/seg.ts\n'
          '#EXT-X-ENDLIST\n',
        );
      } else if (host == 'segments.example.test' &&
          path == '/seg.ts') {
        request.headers.forEach((name, values) {
          segmentHeaders[name.toLowerCase()] = values.join(', ');
        });
        request.response.headers.contentType = ContentType('video', 'mp2t');
        request.response.add([1, 2, 3]);
      } else {
        request.response.statusCode = 404;
      }
      await request.response.close();
    });
    final transport = StreamTransport(
      allowedHosts: const <String>{},
      addressPolicy: const StreamAddressPolicy.isolatedLoopbackForTesting(
        allowInsecureHttp: true,
      ),
      hostPolicy: StreamTransportHostPolicy.publicHttpsMediaOnly,
      timeout: const Duration(seconds: 3),
      minimumRequestInterval: Duration.zero,
      resolveHostForTesting: (_) async => <InternetAddress>[
        InternetAddress.loopbackIPv4,
      ],
    );
    addTearDown(transport.close);
    final lease = await StreamMediaLease.start(
      transport: transport,
      sourceUri: Uri.parse(
        'http://media.example.test:${upstream.port}/hls/media.m3u8',
      ),
      headers: const <String, String>{
        'Referer': 'https://page.example/watch',
        'User-Agent': 'VelaFixture/1.0',
        'Origin': 'https://page.example',
        'Cookie': 'session=secret',
        'Authorization': 'Bearer secret',
      },
    );
    addTearDown(lease.release);
    expect(originHeaders['origin'], 'https://page.example');
    expect(originHeaders['user-agent'], 'VelaFixture/1.0');
    expect(originHeaders['cookie'], 'session=secret');
    expect(originHeaders.containsKey('authorization'), isFalse);

    final media = await _local(lease.manifestUri);
    expect(media.status, 200);
    final segmentUri = Uri.parse(
      media.text
          .split('\n')
          .map((line) => line.trim())
          .firstWhere((line) => line.isNotEmpty && !line.startsWith('#')),
    );
    final segment = await _local(segmentUri);
    expect(segment.status, 200);
    expect(segment.bytes, [1, 2, 3]);
    expect(segmentHeaders['origin'], 'https://page.example');
    expect(segmentHeaders['user-agent'], 'VelaFixture/1.0');
    expect(segmentHeaders.containsKey('referer'), isFalse);
    expect(segmentHeaders.containsKey('cookie'), isFalse);
  });

  test('public HLS allows AES-128 key lease and blocks loopback key SSRF', () async {
    final keyBytes = List<int>.generate(16, (index) => 0xa0 + index);
    final upstream = await _serve((request) async {
      final host = request.requestedUri.host;
      final path = request.uri.path;
      if (path == '/hls/public.m3u8' || path == '/hls/loopback.m3u8') {
        request.response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
        );
        final keyHost = path.endsWith('loopback.m3u8')
            ? '127.0.0.1'
            : 'keys.example.test';
        request.response.write(
          '#EXTM3U\n'
          '#EXT-X-TARGETDURATION:1\n'
          '#EXT-X-PLAYLIST-TYPE:VOD\n'
          '#EXT-X-KEY:METHOD=AES-128,URI="http://$keyHost:${request.requestedUri.port}/key.bin"\n'
          '#EXTINF:1.0,\nseg.ts\n'
          '#EXT-X-ENDLIST\n',
        );
      } else if (host == 'keys.example.test' && path == '/key.bin') {
        request.response.headers.contentType = ContentType(
          'application',
          'octet-stream',
        );
        request.response.add(keyBytes);
      } else if (host == 'media.example.test' && path == '/seg.ts') {
        request.response.headers.contentType = ContentType('video', 'mp2t');
        request.response.add([4, 5, 6]);
      } else {
        request.response.statusCode = 404;
      }
      await request.response.close();
    });
    final transport = StreamTransport(
      allowedHosts: const <String>{},
      addressPolicy: const StreamAddressPolicy.isolatedLoopbackForTesting(
        allowInsecureHttp: true,
      ),
      hostPolicy: StreamTransportHostPolicy.publicHttpsMediaOnly,
      timeout: const Duration(seconds: 3),
      minimumRequestInterval: Duration.zero,
      resolveHostForTesting: (_) async => <InternetAddress>[
        InternetAddress.loopbackIPv4,
      ],
    );
    addTearDown(transport.close);
    final lease = await StreamMediaLease.start(
      transport: transport,
      sourceUri: Uri.parse(
        'http://media.example.test:${upstream.port}/hls/public.m3u8',
      ),
    );
    addTearDown(lease.release);
    final media = await _local(lease.manifestUri);
    expect(media.status, 200);
    final keyLine = media.text
        .split('\n')
        .firstWhere((line) => line.startsWith('#EXT-X-KEY:'));
    expect(keyLine, contains('METHOD=AES-128'));
    expect(keyLine, isNot(contains('keys.example.test')));
    final keyUri = Uri.parse(
      RegExp(r'URI="([^"]+)"').firstMatch(keyLine)!.group(1)!,
    );
    expect(keyUri.host, '127.0.0.1');
    expect(keyUri.port, lease.port);
    final fetchedKey = await _local(keyUri);
    expect(fetchedKey.status, 200);
    expect(fetchedKey.bytes, keyBytes);

    await expectLater(
      StreamMediaLease.start(
        transport: transport,
        sourceUri: Uri.parse(
          'http://media.example.test:${upstream.port}/hls/loopback.m3u8',
        ),
      ),
      throwsA(
        isA<StreamMediaLeaseException>().having(
          (error) => error.error,
          'error',
          StreamMediaLeaseError.sourceRejected,
        ),
      ),
    );
  });

  test('retries HLS manifest in three header stages on 403 and keeps final headers', () async {
    final keyBytes = List<int>.generate(16, (index) => index + 1);
    final seen = <({
      String path,
      String? referer,
      String? origin,
      String? userAgent,
      String? accept,
      String? acceptLanguage,
    })>[];
    final upstream = await _serve((request) async {
      final path = request.uri.path;
      final referer = request.headers.value('referer');
      final origin = request.headers.value('origin');
      final userAgent = request.headers.value('user-agent');
      final accept = request.headers.value('accept');
      final acceptLanguage = request.headers.value('accept-language');
      seen.add((
        path: path,
        referer: referer,
        origin: origin,
        userAgent: userAgent,
        accept: accept,
        acceptLanguage: acceptLanguage,
      ));
      if (path == '/hls/reject.m3u8' &&
          (referer != null || origin != null)) {
        request.response.statusCode = 403;
        await request.response.close();
        return;
      }
      request.response.headers.contentType = ContentType(
        'application',
        'vnd.apple.mpegurl',
      );
      if (path == '/hls/reject.m3u8') {
        request.response.write(
          '#EXTM3U\n'
          '#EXT-X-TARGETDURATION:1\n'
          '#EXT-X-PLAYLIST-TYPE:VOD\n'
          '#EXT-X-KEY:METHOD=AES-128,URI="k.key",IV=0x00000000000000000000000000000001\n'
          '#EXTINF:1.0,\nseg.ts\n'
          '#EXT-X-ENDLIST\n',
        );
      } else if (path == '/hls/k.key') {
        request.response.headers.contentType = ContentType(
          'application',
          'octet-stream',
        );
        request.response.add(keyBytes);
      } else if (path == '/hls/seg.ts') {
        request.response.headers.contentType = ContentType('video', 'mp2t');
        request.response.add([1, 2, 3]);
      } else {
        request.response.statusCode = 404;
      }
      await request.response.close();
    });
    final transport = _loopback({'127.0.0.1'});
    addTearDown(transport.close);
    final lease = await StreamMediaLease.start(
      transport: transport,
      sourceUri: _url(upstream, '/hls/reject.m3u8'),
      headers: const <String, String>{
        'Referer': 'https://origin.example.test/page',
        'Origin': 'https://origin.example.test',
        'User-Agent': 'VelaHls/1.0',
      },
    );
    addTearDown(lease.release);
    final media = await _local(lease.manifestUri);
    expect(media.status, 200);
    final segmentUri = Uri.parse(
      media.text
          .split('\n')
          .map((line) => line.trim())
          .firstWhere((line) => line.isNotEmpty && !line.startsWith('#')),
    );
    final segment = await _local(segmentUri);
    expect(segment.status, 200);
    expect(segment.bytes, [1, 2, 3]);
    final keyUri = Uri.parse(
      RegExp(r'URI="([^"]+)"').firstMatch(media.text)!.group(1)!,
    );
    final key = await _local(keyUri);
    expect(key.status, 200);
    expect(key.bytes, keyBytes);

    final previous = seen.length;
    final cached = await StreamMediaLease.start(
      transport: transport,
      sourceUri: _url(upstream, '/hls/reject.m3u8'),
      prefetchInitialSegments: false,
      headers: const {
        'Referer': 'https://example.invalid/page',
        'Origin': 'https://example.invalid',
        'User-Agent': 'VelaHls/1.0',
      },
    );
    addTearDown(cached.release);
    expect(seen.length, previous + 1);
    expect(seen.first.referer, 'https://origin.example.test/page');
    expect(seen.first.origin, 'https://origin.example.test');
    expect(seen.length, greaterThanOrEqualTo(5));
    expect(seen[1].referer, 'https://origin.example.test/page');
    expect(seen[1].origin, isNull);
    for (final request in seen.skip(2)) {
      expect(request.referer, isNull, reason: request.path);
      expect(request.origin, isNull, reason: request.path);
      expect(request.userAgent, 'VelaHls/1.0', reason: request.path);
    }
    for (final request in seen) {
      expect(request.accept, '*/*');
      expect(request.acceptLanguage, 'zh-CN,zh;q=0.9,en;q=0.8');
    }
  });

  test('preserves explicit Accept and Accept-Language headers', () async {
    final seen = <Map<String, String>>[];
    final upstream = await _serve((request) async {
      seen.add(<String, String>{
        'accept': request.headers.value('accept') ?? '',
        'accept-language': request.headers.value('accept-language') ?? '',
      });
      if (request.uri.path == '/hls/media.m3u8') {
        request.response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
        );
        request.response.write(
          '#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1.0,\nseg0.ts\n'
          '#EXT-X-ENDLIST\n',
        );
      } else if (request.uri.path == '/hls/seg0.ts') {
        request.response.headers.contentType = ContentType('video', 'mp2t');
        request.response.add([1, 2, 3]);
      } else {
        request.response.statusCode = 404;
      }
      await request.response.close();
    });
    final transport = _loopback({'127.0.0.1'});
    addTearDown(transport.close);
    final lease = await StreamMediaLease.start(
      transport: transport,
      sourceUri: _url(upstream, '/hls/media.m3u8'),
      headers: const <String, String>{
        'Accept': 'application/vnd.apple.mpegurl',
        'Accept-Language': 'en-US',
      },
    );
    addTearDown(lease.release);
    final media = await _local(lease.manifestUri);
    final segmentUri = Uri.parse(
      media.text
          .split('\n')
          .map((line) => line.trim())
          .firstWhere((line) => line.isNotEmpty && !line.startsWith('#')),
    );
    expect((await _local(segmentUri)).status, 200);
    expect(seen, isNotEmpty);
    for (final headers in seen) {
      expect(headers['accept'], 'application/vnd.apple.mpegurl');
      expect(headers['accept-language'], 'en-US');
    }
  });

  test('adds default desktop browser User-Agent when headers omit it', () async {
    final userAgents = <String?>[];
    final upstream = await _serve((request) async {
      userAgents.add(request.headers.value('user-agent'));
      final path = request.uri.path;
      if (path == '/hls/media.m3u8') {
        request.response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
        );
        request.response.write(_mediaPlaylist);
      } else if (path == '/hls/seg0.ts') {
        request.response.headers.contentType = ContentType('video', 'mp2t');
        request.response.add([1, 2, 3]);
      } else {
        request.response.statusCode = 404;
      }
      await request.response.close();
    });
    final transport = _loopback({'127.0.0.1'});
    addTearDown(transport.close);
    final lease = await StreamMediaLease.start(
      transport: transport,
      sourceUri: _url(upstream, '/hls/media.m3u8'),
    );
    addTearDown(lease.release);
    final media = await _local(lease.manifestUri);
    final segmentUri = Uri.parse(
      media.text
          .split('\n')
          .map((line) => line.trim())
          .firstWhere((line) => line.isNotEmpty && !line.startsWith('#')),
    );
    expect((await _local(segmentUri)).status, 200);
    expect(userAgents, isNotEmpty);
    for (final userAgent in userAgents) {
      expect(userAgent, contains('Mozilla/5.0'));
      expect(userAgent, contains('Chrome/'));
    }
  });

  test('public HLS rejects rendition URI pointing to loopback', () async {
    final upstream = await _serve((request) async {
      if (request.uri.path == '/hls/master.m3u8') {
        request.response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
        );
        request.response.write(
          '#EXTM3U\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="Japanese",DEFAULT=YES,URI="http://127.0.0.1:${request.requestedUri.port}/hls/media.m3u8"\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=100,AUDIO="aud"\n'
          'media.m3u8\n',
        );
      } else if (request.uri.path == '/hls/media.m3u8') {
        request.response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
        );
        request.response.write(_mediaPlaylist);
      } else {
        request.response.statusCode = 404;
      }
      await request.response.close();
    });
    final transport = StreamTransport(
      allowedHosts: const <String>{},
      addressPolicy: const StreamAddressPolicy.isolatedLoopbackForTesting(
        allowInsecureHttp: true,
      ),
      hostPolicy: StreamTransportHostPolicy.publicHttpsMediaOnly,
      timeout: const Duration(seconds: 3),
      minimumRequestInterval: Duration.zero,
      resolveHostForTesting: (_) async => <InternetAddress>[
        InternetAddress.loopbackIPv4,
      ],
    );
    addTearDown(transport.close);
    await expectLater(
      StreamMediaLease.start(
        transport: transport,
        sourceUri: Uri.parse(
          'http://media.example.test:${upstream.port}/hls/master.m3u8',
        ),
      ),
      throwsA(
        isA<StreamMediaLeaseException>().having(
          (error) => error.error,
          'error',
          StreamMediaLeaseError.sourceRejected,
        ),
      ),
    );
  });

  test('release cancels in-flight upstream fetches and closes listener', () async {
    final upstreamReached = Completer<void>();
    final releaseGate = Completer<void>();
    final upstream = await _serve((request) async {
      final path = request.uri.path;
      if (path == '/hls/media.m3u8') {
        request.response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
        );
        request.response.write(
          '#EXTM3U\n'
          '#EXT-X-TARGETDURATION:1\n'
          '#EXTINF:1.0,\nseg0.ts\n'
          '#EXT-X-ENDLIST\n',
        );
        await request.response.close();
        return;
      }
      if (path == '/hls/seg0.ts') {
        if (!upstreamReached.isCompleted) upstreamReached.complete();
        await releaseGate.future;
        try {
          request.response.headers.contentType = ContentType('video', 'mp2t');
          request.response.add([1, 2, 3]);
          await request.response.close();
        } catch (_) {}
        return;
      }
      request.response.statusCode = 404;
      await request.response.close();
    });
    final transport = _loopback({'127.0.0.1'}, timeout: const Duration(seconds: 8));
    addTearDown(transport.close);
    StreamRequestCancellation? observedToken;
    final lease = await StreamMediaLease.start(
      transport: transport,
      sourceUri: _url(upstream, '/hls/media.m3u8'),
      resourceFetcher: (uri, {headers, maxBytes, cancellation}) {
        observedToken = cancellation;
        return transport.get(
          uri,
          headers: headers ?? const <String, String>{},
          maxBytes: maxBytes,
          cancellation: cancellation,
        );
      },
    );
    final media = await _local(lease.manifestUri);
    final segmentUri = Uri.parse(
      media.text
          .split('\n')
          .map((line) => line.trim())
          .firstWhere((line) => line.isNotEmpty && !line.startsWith('#')),
    );
    final pendingLocal = _local(segmentUri).then(
      (response) => response.status,
      onError: (Object _) => 0,
    );
    await upstreamReached.future.timeout(const Duration(seconds: 3));
    expect(observedToken, isNotNull);
    expect(observedToken!.isCancelled, isFalse);
    await lease.release();
    expect(lease.isReleased, isTrue);
    expect(observedToken!.isCancelled, isTrue);
    if (!releaseGate.isCompleted) releaseGate.complete();
    final localStatus = await pendingLocal.timeout(const Duration(seconds: 3));
    expect(localStatus == 0 || localStatus == 503, isTrue);
    await expectLater(
      _local(lease.manifestUri),
      throwsA(anything),
    );
    await lease.release();
  });

  test('caps concurrent upstream fetches', () async {
    final upstream = await _serve((request) async {
      final path = request.uri.path;
      if (path == '/hls/media.m3u8') {
        request.response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
        );
        request.response.write(_mediaPlaylist);
      } else if (path == '/hls/seg0.ts' || path == '/hls/seg1.ts') {
        await Future<void>.delayed(const Duration(milliseconds: 40));
        request.response.headers.contentType = ContentType('video', 'mp2t');
        request.response.add([path.endsWith('seg0.ts') ? 1 : 2]);
      } else {
        request.response.statusCode = 404;
      }
      await request.response.close();
    });
    final transport = _loopback({'127.0.0.1'});
    addTearDown(transport.close);
    var active = 0;
    var peak = 0;
    final lease = await StreamMediaLease.start(
      transport: transport,
      sourceUri: _url(upstream, '/hls/media.m3u8'),
      maxConcurrentRequests: 1,
      timeout: const Duration(seconds: 5),
      resourceFetcher: (uri, {headers, maxBytes, cancellation}) async {
        active++;
        if (active > peak) peak = active;
        try {
          return await transport.get(
            uri,
            headers: headers ?? const <String, String>{},
            maxBytes: maxBytes,
            cancellation: cancellation,
          );
        } finally {
          active--;
        }
      },
    );
    addTearDown(lease.release);
    final media = await _local(lease.manifestUri);
    final segmentUris = media.text
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty && !line.startsWith('#'))
        .map(Uri.parse)
        .toList();
    expect(segmentUris, hasLength(2));
    final responses = await Future.wait([
      _local(segmentUris[0]),
      _local(segmentUris[1]),
    ]);
    expect(responses.map((r) => r.status), everyElement(200));
    expect(peak, 1);
  });

  test('byte cache is bounded LRU and evicted segments are fetched again', () async {
    final payloads = <Uint8List>[
      Uint8List.fromList(<int>[1, 2, 3, 4]),
      Uint8List.fromList(<int>[5, 6, 7, 8]),
      Uint8List.fromList(<int>[9, 10, 11, 12]),
    ];
    final upstreamHits = <String, int>{};
    final upstream = await _serve((request) async {
      final path = request.uri.path;
      if (path == '/hls/media.m3u8') {
        request.response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
        );
        request.response.write(
          '#EXTM3U\n'
          '#EXT-X-TARGETDURATION:1\n'
          '#EXTINF:1.0,\nseg0.ts\n'
          '#EXTINF:1.0,\nseg1.ts\n'
          '#EXTINF:1.0,\nseg2.ts\n'
          '#EXT-X-ENDLIST\n',
        );
      } else {
        final index = <String, int>{
          '/hls/seg0.ts': 0,
          '/hls/seg1.ts': 1,
          '/hls/seg2.ts': 2,
        }[path];
        if (index == null) {
          request.response.statusCode = 404;
        } else {
          upstreamHits[path] = (upstreamHits[path] ?? 0) + 1;
          request.response.headers.contentType = ContentType('video', 'mp2t');
          request.response.add(payloads[index]);
        }
      }
      await request.response.close();
    });
    final transport = _loopback({'127.0.0.1'});
    addTearDown(transport.close);
    final lease = await StreamMediaLease.start(
      transport: transport,
      sourceUri: _url(upstream, '/hls/media.m3u8'),
      maxCacheBytes: 8,
      prefetchInitialSegments: false,
    );
    addTearDown(lease.release);
    final media = await _local(lease.manifestUri);
    final segmentUris = media.text
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty && !line.startsWith('#'))
        .map(Uri.parse)
        .toList();
    expect(segmentUris, hasLength(3));
    expect(lease.cachedResourceBytes, 0);

    expect((await _local(segmentUris[0])).bytes, payloads[0].toList());
    expect(lease.cachedResourceBytes, 4);
    expect((await _local(segmentUris[1])).bytes, payloads[1].toList());
    expect(lease.cachedResourceBytes, 8);
    expect((await _local(segmentUris[2])).bytes, payloads[2].toList());
    expect(lease.cachedResourceBytes, lessThanOrEqualTo(8));
    expect(upstreamHits['/hls/seg0.ts'], 1);

    expect((await _local(segmentUris[0])).bytes, payloads[0].toList());
    expect(lease.cachedResourceBytes, lessThanOrEqualTo(8));
    expect(upstreamHits['/hls/seg0.ts'], 2);

    await lease.release();
    expect(lease.cachedResourceBytes, 0);
  });

  test('prefetches key, init section, and first 2 segments and deduplicates concurrent local request', () async {
    final seg0Started = Completer<void>();
    final seg0Gate = Completer<void>();
    final upstreamHits = <String, int>{};
    final upstreamOrder = <String>[];
    final upstream = await _serve((request) async {
      final path = request.uri.path;
      if (path == '/hls/media.m3u8') {
        request.response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
        );
        request.response.write(
          '#EXTM3U\n'
          '#EXT-X-VERSION:7\n'
          '#EXT-X-TARGETDURATION:1\n'
          '#EXT-X-KEY:METHOD=AES-128,URI="key.bin"\n'
          '#EXT-X-MAP:URI="init.mp4"\n'
          '#EXTINF:1.0,\nseg0.ts\n'
          '#EXTINF:1.0,\nseg1.ts\n'
          '#EXTINF:1.0,\nseg2.ts\n'
          '#EXT-X-ENDLIST\n',
        );
        await request.response.close();
        return;
      }
      upstreamHits[path] = (upstreamHits[path] ?? 0) + 1;
      upstreamOrder.add(path);
      if (path == '/hls/seg0.ts') {
        if (!seg0Started.isCompleted) seg0Started.complete();
        await seg0Gate.future;
        request.response.headers.contentType = ContentType('video', 'mp2t');
        request.response.add([10, 20, 30, 40]);
      } else if (path == '/hls/key.bin') {
        request.response.headers.contentType = ContentType(
          'application',
          'octet-stream',
        );
        request.response.add(List<int>.filled(16, 7));
      } else if (path == '/hls/init.mp4') {
        request.response.headers.contentType = ContentType('video', 'mp4');
        request.response.add([9, 8, 7]);
      } else if (path == '/hls/seg1.ts') {
        request.response.headers.contentType = ContentType('video', 'mp2t');
        request.response.add([50, 60]);
      } else if (path == '/hls/seg2.ts') {
        request.response.headers.contentType = ContentType('video', 'mp2t');
        request.response.add([70, 80]);
      } else {
        request.response.statusCode = 404;
      }
      await request.response.close();
    });
    final transport = _loopback({'127.0.0.1'});
    addTearDown(transport.close);
    final lease = await StreamMediaLease.start(
      transport: transport,
      sourceUri: _url(upstream, '/hls/media.m3u8'),
      prefetchInitialSegments: true,
    );
    addTearDown(lease.release);

    final media = await _local(lease.manifestUri);
    final segmentUris = media.text
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty && !line.startsWith('#'))
        .map(Uri.parse)
        .toList();
    expect(segmentUris, hasLength(3));

    await seg0Started.future.timeout(const Duration(seconds: 3));
    final concurrentSeg0 = _local(segmentUris[0]);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    seg0Gate.complete();

    final seg0Response = await concurrentSeg0.timeout(const Duration(seconds: 3));
    expect(seg0Response.status, 200);
    expect(seg0Response.bytes, [10, 20, 30, 40]);

    final seg1Response = await _local(segmentUris[1]);
    expect(seg1Response.status, 200);
    expect(seg1Response.bytes, [50, 60]);

    expect(upstreamHits['/hls/key.bin'], 1);
    expect(upstreamHits['/hls/init.mp4'], 1);
    expect(upstreamHits['/hls/seg0.ts'], 1);
    expect(upstreamHits['/hls/seg1.ts'], 1);
    expect(upstreamHits['/hls/seg2.ts'], isNull);
    expect(upstreamOrder.indexOf('/hls/key.bin'), lessThan(upstreamOrder.indexOf('/hls/seg0.ts')));
  });

  test('release cancels in-flight background prefetch cleanly without errors', () async {
    final prefetchReached = Completer<void>();
    final upstreamGate = Completer<void>();
    final upstream = await _serve((request) async {
      final path = request.uri.path;
      if (path == '/hls/media.m3u8') {
        request.response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
        );
        request.response.write(_mediaPlaylist);
        await request.response.close();
        return;
      }
      if (path == '/hls/seg0.ts') {
        if (!prefetchReached.isCompleted) prefetchReached.complete();
        await upstreamGate.future;
        try {
          request.response.headers.contentType = ContentType('video', 'mp2t');
          request.response.add([1, 2, 3]);
          await request.response.close();
        } catch (_) {}
        return;
      }
      request.response.statusCode = 404;
      await request.response.close();
    });
    final transport = _loopback({'127.0.0.1'}, timeout: const Duration(seconds: 8));
    addTearDown(transport.close);
    final observedCancels = <StreamRequestCancellation>[];
    final lease = await StreamMediaLease.start(
      transport: transport,
      sourceUri: _url(upstream, '/hls/media.m3u8'),
      prefetchInitialSegments: true,
      resourceFetcher: (uri, {headers, maxBytes, cancellation}) {
        if (cancellation != null) observedCancels.add(cancellation);
        return transport.get(
          uri,
          headers: headers ?? const <String, String>{},
          maxBytes: maxBytes,
          cancellation: cancellation,
        );
      },
    );

    await prefetchReached.future.timeout(const Duration(seconds: 3));
    expect(observedCancels, isNotEmpty);
    await lease.release();
    expect(lease.isReleased, isTrue);
    expect(observedCancels.every((token) => token.isCancelled), isTrue);
    if (!upstreamGate.isCompleted) upstreamGate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 20));
  });

  test('forwards Cookie to same-origin manifest/key/segment and strips Cookie and Referer cross-origin', () async {
    const cookieValue = 'sid=hls_secret_123; tok=abc';
    final sameOriginCookies = <String, String?>{};
    final crossOriginHeaders = <String, String?>{};
    final crossOrigin = await _serve((request) async {
      crossOriginHeaders['cookie'] = request.headers.value(
        HttpHeaders.cookieHeader,
      );
      crossOriginHeaders['referer'] = request.headers.value(
        HttpHeaders.refererHeader,
      );
      request.response.headers.contentType = ContentType('video', 'mp2t');
      request.response.add([99, 98, 97]);
      await request.response.close();
    });
    final crossSegUrl = Uri.parse(
      'http://cdn.example.test:${crossOrigin.port}/cdn/seg1.ts',
    );
    final sameOrigin = await _serve((request) async {
      sameOriginCookies[request.uri.path] = request.headers.value(
        HttpHeaders.cookieHeader,
      );
      if (request.uri.path == '/hls/media.m3u8') {
        request.response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
        );
        request.response.write(
          '#EXTM3U\n'
          '#EXT-X-VERSION:3\n'
          '#EXT-X-TARGETDURATION:1\n'
          '#EXT-X-KEY:METHOD=AES-128,URI="key.bin"\n'
          '#EXTINF:1.0,\nseg0.ts\n'
          '#EXTINF:1.0,\n$crossSegUrl\n'
          '#EXT-X-ENDLIST\n',
        );
      } else if (request.uri.path == '/hls/key.bin') {
        request.response.headers.contentType = ContentType(
          'application',
          'octet-stream',
        );
        request.response.add(List<int>.filled(16, 1));
      } else if (request.uri.path == '/hls/seg0.ts') {
        request.response.headers.contentType = ContentType('video', 'mp2t');
        request.response.add([1, 2, 3, 4]);
      } else {
        request.response.statusCode = 404;
      }
      await request.response.close();
    });
    final manifestSourceUri = Uri.parse(
      'http://media.example.test:${sameOrigin.port}/hls/media.m3u8',
    );
    final sameSegUri = Uri.parse(
      'http://media.example.test:${sameOrigin.port}/hls/seg0.ts',
    );
    final transport = StreamTransport(
      allowedHosts: const <String>{},
      addressPolicy: _loopbackPolicy,
      hostPolicy: StreamTransportHostPolicy.publicHttpsMediaOnly,
      timeout: const Duration(seconds: 4),
      maxResponseBytes: 1024 * 1024,
      maxConcurrentRequests: 4,
      minimumRequestInterval: Duration.zero,
      resolveHostForTesting: (_) async => <InternetAddress>[
        InternetAddress.loopbackIPv4,
      ],
    );
    addTearDown(transport.close);
    final lease = await StreamMediaLease.start(
      transport: transport,
      sourceUri: manifestSourceUri,
      headers: const <String, String>{
        'Cookie': cookieValue,
        'Referer': 'https://player.example.test/watch',
      },
      prefetchInitialSegments: false,
    );
    addTearDown(lease.release);

    const leaseHeaders = <String, String>{
      'Cookie': cookieValue,
      'Referer': 'https://player.example.test/watch',
    };
    final mediaOrigin = manifestSourceUri.origin;
    expect(
      StreamMediaLease.headersForResource(
        leaseHeaders,
        mediaOrigin: mediaOrigin,
        resourceUri: sameSegUri,
      )['Cookie'],
      cookieValue,
    );
    final crossResourceHeaders = StreamMediaLease.headersForResource(
      leaseHeaders,
      mediaOrigin: mediaOrigin,
      resourceUri: crossSegUrl,
    );
    expect(crossResourceHeaders.containsKey('Cookie'), isFalse);
    expect(crossResourceHeaders.containsKey('Referer'), isFalse);

    final media = await _local(lease.manifestUri);
    final keyLine = media.text
        .split('\n')
        .firstWhere((line) => line.startsWith('#EXT-X-KEY:'));
    final keyMatch = RegExp(r'URI="([^"]+)"').firstMatch(keyLine);
    expect(keyMatch, isNotNull);
    final keyResp = await _local(Uri.parse(keyMatch!.group(1)!));
    expect(keyResp.status, 200);

    final segmentUris = media.text
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty && !line.startsWith('#'))
        .map(Uri.parse)
        .toList();
    expect(segmentUris, hasLength(2));
    expect((await _local(segmentUris[0])).bytes, [1, 2, 3, 4]);
    expect((await _local(segmentUris[1])).bytes, [99, 98, 97]);

    expect(sameOriginCookies['/hls/media.m3u8'], cookieValue);
    expect(sameOriginCookies['/hls/key.bin'], cookieValue);
    expect(sameOriginCookies['/hls/seg0.ts'], cookieValue);
    expect(crossOriginHeaders['cookie'], isNull);
    expect(crossOriginHeaders['referer'], isNull);
  });

  test('drops unsafe or oversized Cookie header in StreamMediaLease', () async {
    String? receivedCookie;
    final upstream = await _serve((request) async {
      receivedCookie = request.headers.value(HttpHeaders.cookieHeader);
      request.response.headers.contentType = ContentType(
        'application',
        'vnd.apple.mpegurl',
      );
      request.response.write(_mediaPlaylist);
      await request.response.close();
    });
    final transport = _loopback({'127.0.0.1'});
    addTearDown(transport.close);
    final lease = await StreamMediaLease.start(
      transport: transport,
      sourceUri: _url(upstream, '/hls/media.m3u8'),
      headers: <String, String>{'Cookie': 'sid=bad\r\nX-Inject: 1'},
      prefetchInitialSegments: false,
    );
    addTearDown(lease.release);
    expect(receivedCookie, isNull);
  });
}

const _hlsContentTypePrefix = 'application/vnd.apple.mpegurl';
