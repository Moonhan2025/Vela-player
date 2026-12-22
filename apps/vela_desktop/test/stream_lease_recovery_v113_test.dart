import 'dart:convert';
import 'dart:io';

import 'package:vela_desktop/src/media/remote/auth/stream_media_lease.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_cdn_header_policy_cache.dart';

import 'stream_fix3_v112_test.dart' hide main;

void main() {
  HttpOverrides.global = null;
  setUp(StreamCdnHeaderPolicyCache.shared.clear);
  test('probe policy survives eviction and heals a later 403', () async {
    final upstream = await startUpstream();
    upstream.rejectOriginRequireReferer = true;
    final lease = (await startLease(upstream, headers: {
      'Origin': 'https://example.invalid', 'Referer': 'https://example.invalid/',
    })).lease;
    StreamCdnHeaderPolicyCache.shared.clear();
    final calls = upstream.calls;
    expect((await getLocal(lease.uri, headers: range(16, 31))).body, mp4.sublist(16, 32));
    expect(upstream.calls, calls + 1);
    upstream.rejectOriginRequireReferer = false;
    upstream.rejectRefererOrOrigin = true;
    expect((await getLocal(lease.uri, headers: range(32, 47))).body, mp4.sublist(32, 48));
    expect(upstream.requests.last.headers.containsKey('referer'), isFalse);
  });
  for (final status in [200, 206]) {
    test('HLS byte range requires exact 206 and retains negotiated policy ($status)', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final origins = <String?>[];
      server.listen((r) async {
        final response = r.response;
        final origin = r.headers.value('origin');
        if (r.uri.path.endsWith('m3u8')) {
          if (origin != null) {
            response.statusCode = 403;
          } else {
            response.headers.set('content-type', 'application/vnd.apple.mpegurl');
            response.write('#EXTM3U\n#EXT-X-VERSION:4\n#EXT-X-TARGETDURATION:1\n'
                '#EXTINF:1,\n#EXT-X-BYTERANGE:4@8\nseg.ts\n#EXT-X-ENDLIST\n');
          }
        } else {
          origins.add(origin);
          response.statusCode = status;
          if (status == 206) response.headers.set('content-range', 'bytes 8-11/32');
          response.headers.set('content-type', 'video/mp2t');
          response.contentLength = 4;
          response.add([71, 1, 2, 3]);
        }
        await response.close();
      });
      final lease = await StreamMediaLease.start(
        sourceUri: Uri.parse('http://127.0.0.1:${server.port}/a.m3u8'),
        transport: newTransport(), prefetchInitialSegments: false,
        headers: {'Origin': 'https://example.invalid', 'Referer': 'https://example.invalid/'},
      );
      addTearDown(lease.release);
      StreamCdnHeaderPolicyCache.shared.clear();
      final manifest = await getLocal(lease.manifestUri);
      final segment = Uri.parse(utf8.decode(manifest.body).split('\n').firstWhere((l) => l.startsWith('http')));
      final result = await getLocal(segment, headers: {'Range': ' Bytes=0- '});
      expect(origins, [null]);
      expect(result.status, status == 206 ? 206 : 502);
      if (status == 206) expect(result.body, [71, 1, 2, 3]);
    });
  }

  for (final redirectProbe in [true, false]) {
    test('redirect during probe=$redirectProbe forbids prefix splicing', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final ranges = <String>[];
      server.listen((request) async {
        final range = request.headers.value('range')!;
        if (request.uri.path == '/a') {
          ranges.add(range);
          if (redirectProbe ? ranges.length == 1 : ranges.length == 2) {
            await request.response.redirect(Uri.parse('/b'));
            return;
          }
        }
        final bounds = range.substring(6).split('-').map(int.parse).toList();
        request.response
          ..statusCode = 206
          ..headers.set('etag', '"same"')
          ..headers.set('content-type', 'video/mp4')
          ..headers.set('content-range', 'bytes ${bounds.first}-${bounds.last}/64')
          ..contentLength = bounds.last - bounds.first + 1
          ..add(mp4.sublist(bounds.first, bounds.last + 1));
        await request.response.close();
      });
      final lease = await newManager(maxFetchBytes: 64).open(
        sourceUri: Uri.parse('http://127.0.0.1:${server.port}/a'),
      );
      addTearDown(lease.release);
      expect((await getLocal(lease.uri, headers: {'Range': 'bytes=0-'})).body, mp4);
      expect(ranges, ['bytes=0-15', if (!redirectProbe) 'bytes=16-63', 'bytes=0-63']);
    });
  }
  for (final tag in ['"strong"', 'W/"weak"', null]) {
    test('trimmed open range reuses only strong etag $tag', () async {
      final upstream = await startUpstream();
      upstream.etag = tag;
      final lease = (await startLease(upstream, maxFetchBytes: mp4.length)).lease;
      expect((await getLocal(lease.uri, headers: {'Range': ' Bytes=0- '})).body, mp4);
      expect(upstream.requests.last.headers['range'], tag == '"strong"' ? 'bytes=16-63' : 'bytes=0-63');
    });
  }
  for (final status in [200, 416, 206]) {
    test('restart at zero on $status or changed validator', () async {
      final upstream = await startUpstream();
      upstream.lastModified = null;
      final lease = (await startLease(upstream, maxFetchBytes: mp4.length)).lease;
      if (status == 206) {
        upstream.etag = '"changed"';
      } else {
        upstream.statusOverride = status;
      }
      final response = await getLocal(lease.uri, headers: {'Range': 'bytes=0-'});
      expect(upstream.requests.last.headers['range'], 'bytes=0-63');
      if (status == 200) {
        expect(response.body, mp4);
      } else {
        expect(response.status, 502);
      }
    });
  }
}
