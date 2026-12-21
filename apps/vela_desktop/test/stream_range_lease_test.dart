import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_cdn_header_policy_cache.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_range_lease.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';

import 'stream_fix3_v112_test.dart' hide main;

void main() {
  setUp(StreamCdnHeaderPolicyCache.shared.clear);
  HttpOverrides.global = null;

  group('loopback lease endpoint policy', () {
    test(
      'rejects browser origins and caller headers and forwards only fixed upstream headers',
      () async {
        final upstream = await startUpstream();
        final started = await startLease(
          upstream,
          headers: const <String, String>{'Authorization': 'Bearer fixed-secret-token'},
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
          final response = await getLocal(
            uri,
            headers: <String, String>{...range(0, 15), header.key: header.value},
          );
          expect(response.status, 403, reason: header.key);
        }
        expect(upstream.calls, 1);

        final response = await getLocal(
          uri,
          headers: <String, String>{...range(0, 15), 'user-agent': 'mpv/0.39.0', 'accept': '*/*'},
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
            (request) => !request.headers.values.any((value) => value.contains('attacker-token')),
          ),
          isTrue,
        );
      },
    );

    test('accepts standard harmless mpv headers without forwarding them', () async {
      final upstream = await startUpstream();
      final started = await startLease(
        upstream,
        headers: const <String, String>{'Authorization': 'Bearer fixed-secret-token'},
      );
      final uri = started.lease.uri;
      final response = await rawRequest(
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
      expect(response.body, orderedEquals(mp4.sublist(0, 16)));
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
      final mpvHead = await getLocal(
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
      expect(mpvHead.headers['content-length'], '${mp4.length}');
      expect(mpvHead.headers['accept-ranges'], 'bytes');
      expect(mpvHead.headers.containsKey('etag'), isFalse);
      expect(mpvHead.headers.containsKey('last-modified'), isFalse);
      expect(mpvHead.body, isEmpty);
      final mpvHeadRange = await getLocal(
        uri,
        method: 'HEAD',
        headers: <String, String>{...range(0, 15), 'user-agent': 'mpv/0.39.0', 'accept': '*/*'},
      );
      expect(mpvHeadRange.status, 206);
      expect(mpvHeadRange.headers['content-range'], 'bytes 0-15/${mp4.length}');
      expect(mpvHeadRange.headers['content-length'], '16');
      expect(mpvHeadRange.headers.containsKey('etag'), isFalse);
      expect(mpvHeadRange.body, isEmpty);
      expect(upstream.calls, callsAfterGet);
    });

    test('rejects invalid, missing, multiple and unsatisfiable Range headers', () async {
      final upstream = await startUpstream();
      final started = await startLease(upstream);
      final uri = started.lease.uri;
      for (final value in <String>[
        'bytes=0-1,2-3',
        'bytes=-4',
        'bytes=10-5',
        'bytes=a-b',
        'items=0-1',
        'bytes=0 - 1',
      ]) {
        final response = await getLocal(uri, headers: <String, String>{'range': value});
        expect(response.status, 400, reason: value);
      }
      final missing = await getLocal(uri);
      expect(missing.status, 400);
      final tooFar = await getLocal(
        uri,
        headers: <String, String>{'range': 'bytes=${mp4.length}-'},
      );
      expect(tooFar.status, 416);
      expect(tooFar.headers['content-range'], 'bytes */${mp4.length}');
      expect(upstream.calls, 1);
    });

    test('token paths are random and strong per lease', () async {
      final upstream = await startUpstream();
      final first = await startLease(upstream);
      final second = await startLease(upstream);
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
      final upstream = await startUpstream();
      upstream.rejectOriginRequireReferer = true;
      const headers = {
        'Origin': 'https://example.invalid',
        'Referer': 'https://example.invalid/watch',
      };
      await startLease(upstream, headers: headers);
      expect(upstream.requests, hasLength(2));
      await startLease(upstream, headers: headers);
      expect(upstream.requests, hasLength(3));
      expect(upstream.requests.last.headers['origin'], isNull);
      expect(upstream.requests.last.headers['referer'], headers['Referer']);
    });

    test(
      'F1 bytes=0- verifies the probe before delivery and continues without fetching it twice',
      () async {
        final upstream = await startUpstream();
        final started = await startLease(upstream);
        final gate = upstream.gate = Completer<void>();
        final client = HttpClient()..findProxy = (_) => 'DIRECT';
        addTearDown(() => client.close(force: true));
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });
        final request = await client.getUrl(started.lease.uri);
        request.headers.set('Range', 'bytes=0-');
        var delivered = false;
        final future = request.close().whenComplete(() => delivered = true);
        await waitUntil(() => upstream.calls >= 2);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(delivered, isFalse);
        gate.complete();
        final response = await future.timeout(const Duration(seconds: 2));
        expect(response.statusCode, 206);
        final bytes = <int>[];
        await for (final chunk in response.timeout(const Duration(seconds: 2))) {
          bytes.addAll(chunk);
        }
        expect(bytes, mp4);
        expect(upstream.requests.map((r) => r.headers['range']), [
          'bytes=0-15',
          'bytes=16-31',
          'bytes=32-47',
          'bytes=48-63',
        ]);
      },
    );

    test('forward and backward seeks stream exact bounded bytes with 206 metadata', () async {
      final upstream = await startUpstream();
      final started = await startLease(upstream, maxChunkBytes: 5, maxFetchBytes: 16);
      final uri = started.lease.uri;
      expect(uri.scheme, 'http');
      expect(uri.host, '127.0.0.1');

      final first = await getLocal(uri, headers: range(0, 15));
      expect(first.status, 206);
      expect(first.headers['content-type'], 'video/mp4');
      expect(first.headers['content-range'], 'bytes 0-15/${mp4.length}');
      expect(first.headers['content-length'], '16');
      expect(first.headers.containsKey('etag'), isFalse);
      expect(first.headers.containsKey('last-modified'), isFalse);
      expect(first.body, orderedEquals(mp4.sublist(0, 16)));

      final forward = await getLocal(uri, headers: range(24, 39));
      expect(forward.status, 206);
      expect(forward.headers['content-range'], 'bytes 24-39/${mp4.length}');
      expect(forward.headers['content-length'], '16');
      expect(forward.body, orderedEquals(mp4.sublist(24, 40)));

      final openEnded = await getLocal(uri, headers: range(mp4.length - 8));
      expect(openEnded.status, 206);
      expect(
        openEnded.headers['content-range'],
        'bytes ${mp4.length - 8}-${mp4.length - 1}/${mp4.length}',
      );
      expect(openEnded.body, orderedEquals(mp4.sublist(mp4.length - 8)));

      final backward = await getLocal(uri, headers: range(8, 23));
      expect(backward.status, 206);
      expect(backward.headers['content-range'], 'bytes 8-23/${mp4.length}');
      expect(backward.body, orderedEquals(mp4.sublist(8, 24)));

      final clamped = await getLocal(uri, headers: range(32, 9999));
      expect(clamped.status, 206);
      expect(clamped.headers['content-range'], 'bytes 32-${mp4.length - 1}/${mp4.length}');
      expect(clamped.body, orderedEquals(mp4.sublist(32)));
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

    test(
      'non-206, bad Content-Range, bad length, entity changes and manifests fail closed',
      () async {
        final mutators = <String, void Function(RawUpstream)>{
          'status200': (upstream) {
            upstream.statusOverride = 200;
          },
          'status302': (upstream) {
            upstream.statusOverride = 302;
          },
          'wrongRange': (upstream) {
            upstream.contentRangeOverride = 'bytes 0-14/${mp4.length}';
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
          final upstream = await startUpstream();
          final started = await startLease(upstream);
          entry.value(upstream);
          final response = await getLocal(started.lease.uri, headers: range(24, 39));
          expect(response.status, 502, reason: entry.key);
          expect(response.headers.containsKey('location'), isFalse, reason: entry.key);
          expect(utf8.decode(response.body), isNot(contains('<html>')), reason: entry.key);
          if (entry.key == 'status200') {
            expect(response.body, isNot(orderedEquals(mp4)));
            expect(response.body.length, isNot(equals(mp4.length)));
          }
          await started.lease.release();
          await started.manager.close();
        }
      },
    );

    test('accepts exact ranges with missing length or weak validator changes', () async {
      for (final mutate in <void Function(RawUpstream)>[
        (upstream) => upstream.contentLengthOverride = '',
        (upstream) => upstream.etag = 'W/"v2"',
        (upstream) => upstream.etag = null,
        (upstream) => upstream.etag = 'W/"v1"',
        (upstream) => upstream.etag = 'w/"v1"',
        (upstream) => upstream.lastModified = 'Thu, 22 Oct 2015 07:28:00 GMT',
      ]) {
        final upstream = await startUpstream();
        final started = await startLease(upstream);
        mutate(upstream);
        final response = await getLocal(started.lease.uri, headers: range(24, 39));
        expect(response.status, 206);
        expect(response.body, orderedEquals(mp4.sublist(24, 40)));
        await started.lease.release();
        await started.manager.close();
      }
    });

    test('seekable MP4 forwards first bytes before upstream completes', () async {
      final upstream = await startUpstream();
      final started = await startLease(upstream, maxFetchBytes: 64);
      final gate = upstream.tailGate = Completer<void>();
      final client = HttpClient()..findProxy = (_) => 'DIRECT';
      try {
        final request = await client.getUrl(started.lease.uri);
        request.headers.set('Range', 'bytes=0-63');
        final response = await request.close().timeout(const Duration(seconds: 2));
        expect(response.statusCode, 206);
        final body = StreamIterator(response);
        expect(await body.moveNext().timeout(const Duration(seconds: 2)), isTrue);
        expect(body.current, orderedEquals(mp4.take(8)));
        final bytes = [...body.current];
        gate.complete();
        while (await body.moveNext()) {
          bytes.addAll(body.current);
        }
        expect(bytes, orderedEquals(mp4));
      } finally {
        if (!gate.isCompleted) gate.complete();
        client.close(force: true);
      }
    });

    test('short read and over-read abort instead of completing declared length', () async {
      final shortUpstream = await startUpstream();
      final shortStarted = await startLease(shortUpstream);
      shortUpstream.truncateAfter = 4;
      final shortUri = shortStarted.lease.uri;
      final shortResponse = await getLocal(shortUri, headers: range(0, 15));
      expect(shortResponse.status, 502);
      expect(shortResponse.body, isNot(orderedEquals(mp4.sublist(0, 4))));
      await shortStarted.lease.release();
      await shortStarted.manager.close();

      final overUpstream = await startUpstream();
      final overStarted = await startLease(overUpstream);
      overUpstream.extraByte = true;
      final overResponse = await getLocal(overStarted.lease.uri, headers: range(0, 15));
      expect(overResponse.status, 502);
      await overStarted.lease.release();
      await overStarted.manager.close();
    });

    test('client disconnect cancels upstream and release destroys the lease', () async {
      final upstream = await startUpstream();
      upstream.observeCancellation = true;
      final started = await startLease(upstream);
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
      await waitUntil(() => upstream.calls >= 2, reason: 'upstream range request');
      socket.destroy();
      await waitUntil(
        () => upstream.cancelled?.isCompleted ?? false,
        reason: 'disconnect cancellation',
      );
      final releasedUri = lease.uri;
      await lease.release();
      expect(lease.isReleased, isTrue);
      expect(() => lease.uri, throwsA(isA<StateError>()));
      await expectLater(getLocal(releasedUri, headers: range(0, 15)), throwsA(isA<IOException>()));
      final calls = upstream.calls;
      await started.manager.close();
      expect(upstream.calls, calls);
      expect(upstream.calls, 2);
    });

    test('release cancels active streaming requests and never leaks sensitive strings', () async {
      final upstream = await startUpstream();
      upstream.observeCancellation = true;
      final started = await startLease(
        upstream,
        headers: const <String, String>{'Authorization': 'Bearer fixed-secret-token'},
      );
      final lease = started.lease;
      final uri = lease.uri;
      final token = uri.pathSegments.first;
      expect(lease.toString().contains(token), isFalse);
      expect(lease.toString().contains('fixed-secret-token'), isFalse);
      expect(lease.toString().contains('127.0.0.1'), isFalse);
      expect(lease.toString().contains('video.mp4'), isFalse);
      upstream.gate = Completer<void>();
      final pending = expectLater(getLocal(uri, headers: range(0, 15)), throwsA(anything));
      await waitUntil(() => upstream.calls >= 2, reason: 'upstream range request');
      await lease.release();
      await lease.release();
      await pending;
      await waitUntil(
        () => upstream.cancelled?.isCompleted ?? false,
        reason: 'release cancellation',
      );
      expect(lease.isReleased, isTrue);
      await expectLater(getLocal(uri, headers: range(0, 15)), throwsA(isA<IOException>()));
    });

    test('cancellation during probe aborts immediately and closes the probe request', () async {
      final upstream = await startUpstream();
      upstream.observeCancellation = true;
      upstream.gate = Completer<void>();
      final manager = newManager();
      final cancellation = StreamRequestCancellation();
      final future = manager.open(sourceUri: upstream.sourceUri, cancellation: cancellation);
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
      await waitUntil(() => upstream.calls == 1, reason: 'probe request started');
      cancellation.cancel();
      await expectation;
      await waitUntil(
        () => upstream.cancelled?.isCompleted ?? false,
        reason: 'probe cancellation propagated',
      );
      expect(upstream.calls, 1);
      await manager.close();
    });

    test('upstream failure and failed-open paths release cleanly', () async {
      final upstream = await startUpstream();
      final started = await startLease(upstream);
      upstream.statusOverride = 500;
      final failed = await getLocal(started.lease.uri, headers: range(0, 15));
      expect(failed.status, 502);
      final leasedUri = started.lease.uri;
      await started.lease.release();
      expect(started.lease.isReleased, isTrue);
      expect(() => started.lease.uri, throwsA(isA<StateError>()));
      await expectLater(getLocal(leasedUri, headers: range(0, 15)), throwsA(isA<IOException>()));

      final bad = await startUpstream();
      bad.contentType = 'application/vnd.apple.mpegurl';
      final manager = newManager();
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
      final upstream = await startUpstream();
      upstream.etag = '"strong-etag-isolated"';
      final started = await startLease(
        upstream,
        headers: const <String, String>{'Authorization': 'Bearer fixed-secret-token'},
      );
      final lease = started.lease;
      expect(lease.validatedStrongEtag, '"strong-etag-isolated"');
      expect(lease.toString().contains('strong-etag-isolated'), isFalse);
      expect(lease.toString().contains('"'), isFalse);
      expect(lease.toString().contains('fixed-secret-token'), isFalse);

      final response = await getLocal(
        lease.uri,
        headers: <String, String>{...range(0, 15), 'user-agent': 'mpv/0.39.0', 'accept': '*/*'},
      );
      expect(response.status, 206);
      expect(response.headers.containsKey('etag'), isFalse);
      expect(response.headers.containsKey('last-modified'), isFalse);
      expect(response.body, orderedEquals(mp4.sublist(0, 16)));
      final head = await getLocal(
        lease.uri,
        method: 'HEAD',
        headers: const <String, String>{'user-agent': 'mpv/0.39.0'},
      );
      expect(head.status, 200);
      expect(head.headers.containsKey('etag'), isFalse);
      expect(lease.validatedStrongEtag, '"strong-etag-isolated"');

      upstream.etag = 'W/"strong-etag-isolated"';
      final weakAfterProbe = await getLocal(lease.uri, headers: range(16, 31));
      expect(weakAfterProbe.status, 206);
      expect(weakAfterProbe.headers.containsKey('etag'), isFalse);
      expect(lease.validatedStrongEtag, '"strong-etag-isolated"');

      final weakOnly = await startUpstream();
      weakOnly.etag = 'W/"v1"';
      weakOnly.lastModified = null;
      final weakStarted = await startLease(weakOnly);
      expect(weakStarted.lease.validatedStrongEtag, isNull);
      await weakStarted.lease.release();
      await weakStarted.manager.close();

      final weakWithDate = await startUpstream();
      weakWithDate.etag = 'w/"v1"';
      final weakWithDateStarted = await startLease(weakWithDate);
      expect(weakWithDateStarted.lease.validatedStrongEtag, isNull);
      await weakWithDateStarted.lease.release();
      await weakWithDateStarted.manager.close();

      final lastModifiedOnly = await startUpstream();
      lastModifiedOnly.etag = null;
      final fallback = await startLease(lastModifiedOnly);
      expect(fallback.lease.validatedStrongEtag, isNull);
      final fallbackResponse = await getLocal(fallback.lease.uri, headers: range(0, 15));
      expect(fallbackResponse.status, 206);
      expect(fallbackResponse.headers.containsKey('last-modified'), isFalse);
    });

    test('entity conflict revokes concurrent readers and blocks further seeks', () async {
      final upstream = await startUpstream();
      final lease = (await startLease(upstream)).lease;
      final uri = lease.uri;
      final gate = upstream.gate = Completer<void>();
      final first = expectLater(getLocal(uri, headers: range(0, 15)), throwsA(isA<IOException>()));
      try {
        await waitUntil(() => upstream.calls == 2, reason: 'blocked reader');
        upstream.gate = null;
        upstream.etag = '"replacement"';
        upstream.bytes.fillRange(16, upstream.bytes.length, 0xee);
        final rejected = await getLocal(uri, headers: range(16, 31));
        expect(rejected.status, 502);
        expect(utf8.decode(rejected.body), StreamRangeLeaseError.entityChanged.safeMessage);
        await first.timeout(const Duration(seconds: 2));
        await expectLater(getLocal(uri, headers: range(32, 47)), throwsA(isA<IOException>()));
        expect(upstream.calls, 3);
      } finally {
        gate.complete();
      }
    });

    test('mid-stream strong ETag change truncates before replacement bytes', () async {
      final upstream = await startUpstream();
      final started = await startLease(upstream, maxChunkBytes: 16, maxFetchBytes: 16);
      final lease = started.lease;
      expect(lease.validatedStrongEtag, '"v1"');
      upstream.mutateEtagOnCall = 3;
      final uri = lease.uri;
      final response = await rawRequest(
        uri.port,
        'GET ${uri.path} HTTP/1.1\r\n'
        'Host: 127.0.0.1:${uri.port}\r\n'
        'Range: bytes=0-31\r\n'
        'Connection: close\r\n\r\n',
      );
      expect(response.status, 206);
      expect(response.headers['content-length'], '32');
      expect(response.body, orderedEquals(mp4.sublist(0, 16)));
      expect(lease.isReleased, isTrue);
      expect(lease.validatedStrongEtag, isNull);
      expect(upstream.calls, 3);
    });

    for (final change in [
      'strong ETag',
      'total length',
      'resource path',
      'sequential ETag',
      'late strong ETag',
    ]) {
      test('entity conflict invalidates lease before forwarding $change', () async {
        final upstream = await startUpstream();
        final sequential = change == 'sequential ETag';
        if (sequential) upstream.statusOverride = 200;
        if (change == 'late strong ETag') upstream.etag = null;
        if (change == 'resource path') upstream.location = '/assets/a.mp4?sig=1';
        final lease = (await startLease(upstream)).lease;
        final uri = lease.uri;
        upstream.etag = '"v1"';
        if (upstream.location != null) upstream.location = '/assets/a.mp4?sig=2';
        final headers = sequential ? <String, String>{} : range(16, 31);
        final first = await getLocal(uri, headers: headers);
        expect(first.status, sequential ? 200 : 206);
        upstream.bytes.fillRange(16, upstream.bytes.length, 0xee);
        if (change == 'total length') {
          upstream.totalOverride = mp4.length + 1;
        } else if (change == 'resource path') {
          upstream.location = '/assets/b.mp4?sig=3';
        } else {
          upstream.etag = '"v2"';
        }
        final rejected = await getLocal(uri, headers: headers);
        expect(rejected.status, 502);
        expect(utf8.decode(rejected.body), StreamRangeLeaseError.entityChanged.safeMessage);
        expect(lease.isReleased, isTrue);
        expect(lease.validatedStrongEtag, isNull);
        expect(() => lease.uri, throwsStateError);
        await lease.release();
      });
    }

    test(
      'forwards sanitized Cookie on same-origin range requests and drops unsafe Cookie',
      () async {
        const cookieValue = 'sid=mp4_secret_789; path_ok=1';
        final upstream = await startUpstream();
        final started = await startLease(
          upstream,
          headers: const <String, String>{
            'Cookie': cookieValue,
            'Referer': 'https://origin.example/watch',
          },
        );
        expect(upstream.requests, isNotEmpty);
        expect(upstream.requests.first.headers['cookie'], cookieValue);

        final response = await getLocal(started.lease.uri, headers: range(0, 15));
        expect(response.status, 206);
        expect(response.body, orderedEquals(mp4.sublist(0, 16)));
        expect(upstream.requests.last.headers['cookie'], cookieValue);

        final unsafeUpstream = await startUpstream();
        await expectLater(
          startLease(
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
      },
    );

    test(
      'StreamTransport strips Cookie on cross-origin redirect while preserving same-origin Cookie',
      () async {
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
          request.response.add(mp4);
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
          addressPolicy: loopbackPolicy,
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
      },
    );

    test('accepts Matroska/WebM EBML and FLV container magic bytes and rejects HTML', () async {
      final ebmlBytes = <int>[
        0x1A,
        0x45,
        0xDF,
        0xA3,
        0x9F,
        0x42,
        0x86,
        0x81,
        0x01,
        0x42,
        0xF7,
        0x81,
        0x01,
        0x42,
        0xF2,
        0x81,
        0x04,
        0x42,
        0xF3,
        0x81,
        0x08,
        0x42,
        0x82,
        0x84,
        0x77,
        0x65,
        0x62,
        0x6D,
        0x00,
        0x01,
        0x02,
        0x03,
      ];
      final ebmlUpstream = await startUpstream(initialBytes: ebmlBytes);
      ebmlUpstream.contentType = 'video/x-matroska';
      final ebmlStarted = await startLease(ebmlUpstream);
      final ebmlResp = await getLocal(ebmlStarted.lease.uri, headers: range(0, 15));
      expect(ebmlResp.status, 206);
      expect(ebmlResp.body, orderedEquals(ebmlBytes.sublist(0, 16)));

      final flvBytes = <int>[
        0x46,
        0x4C,
        0x56,
        0x01,
        0x05,
        0x00,
        0x00,
        0x00,
        0x09,
        0x00,
        0x00,
        0x00,
        0x00,
        0x11,
        0x22,
        0x33,
        0x44,
        0x55,
        0x66,
        0x77,
        0x88,
        0x99,
        0xAA,
        0xBB,
      ];
      final flvUpstream = await startUpstream(initialBytes: flvBytes);
      flvUpstream.contentType = 'application/octet-stream';
      final flvStarted = await startLease(flvUpstream);
      final flvResp = await getLocal(flvStarted.lease.uri, headers: range(0, 15));
      expect(flvResp.status, 206);
      expect(flvResp.body, orderedEquals(flvBytes.sublist(0, 16)));

      final htmlUpstream = await startUpstream(
        initialBytes: utf8.encode('<html><body>not a video stream</body></html>'),
      );
      htmlUpstream.contentType = 'application/octet-stream';
      await expectLater(
        startLease(htmlUpstream),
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
        0x1A,
        0x45,
        0xDF,
        0xA3,
        0x9F,
        0x42,
        0x86,
        0x81,
        0x01,
        0x42,
        0xF7,
        0x81,
        0x01,
        0x42,
        0xF2,
        0x81,
        0x04,
        0x42,
        0xF3,
        0x81,
        0x08,
        0x42,
        0x82,
        0x84,
        0x77,
        0x65,
        0x62,
        0x6D,
        0x00,
        0x01,
        0x02,
        0x03,
      ];
      final upstream = await startUpstream(initialBytes: ebmlBytes);
      upstream.contentType = 'application/octet-stream';
      final started = await startLease(upstream);

      final firstResp = await getLocal(started.lease.uri, headers: range(0, 15));
      expect(firstResp.status, 206);
      expect(firstResp.headers['content-type'], 'video/x-matroska');
      expect(firstResp.body, orderedEquals(ebmlBytes.sublist(0, 16)));

      final followUpResp = await getLocal(started.lease.uri, headers: range(16, 31));
      expect(followUpResp.status, 206);
      expect(followUpResp.headers['content-type'], 'video/x-matroska');
      expect(followUpResp.body, orderedEquals(ebmlBytes.sublist(16, 32)));
    });
  });
  for (final change in ['missing', 'weak', 'modified', 'etag', 'length']) {
    test('Fix3 0- discards stale prefix on $change', () async {
      final upstream = await startUpstream();
      final lease = (await startLease(upstream)).lease;
      upstream.bytes[15] = 1;
      switch (change) {
        case 'missing':
          upstream.etag = null;
        case 'weak':
          upstream.etag = 'W/"v1"';
        case 'modified':
          upstream.lastModified = 'Thu, 22 Oct 2015 07:28:00 GMT';
        case 'etag':
          upstream.etag = '"new"';
        case 'length':
          upstream.totalOverride = 100;
      }
      final response = await getLocal(lease.uri, headers: {'Range': 'bytes=0-'});
      expect(upstream.requests.skip(1).any((r) => r.headers['range'] == 'bytes=0-15'), isTrue);
      if (change == 'length' || change == 'etag') {
        expect(response.status, 502);
      } else {
        expect(response.body, upstream.bytes);
      }
    });
  }
  test('Fix3 later Range 403 retries and invalidates', () async {
    final upstream = await startUpstream();
    final lease = (await startLease(
      upstream,
      headers: {'Referer': 'https://example.invalid/', 'Origin': 'https://example.invalid'},
    )).lease;
    upstream.rejectRefererOrOrigin = true;
    expect((await getLocal(lease.uri, headers: range(16, 47))).body, mp4.sublist(16, 48));
    final cache = StreamCdnHeaderPolicyCache.shared;
    expect(cache.lookup(upstream.sourceUri), StreamCdnHeaderPolicy.bare);
    upstream.rejectRefererOrOrigin = false;
    upstream.statusOverride = 403;
    expect((await getLocal(lease.uri, headers: range(16, 31))).status, 502);
    expect(cache.lookup(upstream.sourceUri), isNull);
  });
  test('Helium full response after probe restarts at zero without duplicating the prefix', () async {
    final upstream = await startUpstream();
    upstream.lastModified = null;
    final lease = (await startLease(upstream, maxFetchBytes: mp4.length)).lease;
    upstream.statusOverride = 200;
    final response = await getLocal(lease.uri, headers: {'Range': ' Bytes=0- '});
    expect(response.body, mp4);
    expect(upstream.requests.map((r) => r.headers['range']),
        ['bytes=0-15', 'bytes=16-63', 'bytes=0-63']);
  });
  test('Fix3 sequential probe can become seekable upstream', () async {
    final upstream = await startUpstream();
    upstream.statusOverride = 200;
    final lease = (await startLease(upstream)).lease;
    upstream.statusOverride = null;
    final response = await getLocal(lease.uri, headers: {'Range': 'bytes=0-'});
    expect(response.status, 200);
    expect(response.body, mp4);
  });
  test('Fix3 half-open local request expires', () async {
    final upstream = await startUpstream();
    final lease = (await startLease(upstream)).lease;
    final socket = await Socket.connect(lease.uri.host, lease.uri.port);
    addTearDown(socket.destroy);
    socket.write('GET / HTTP/1.1\r\n');
    await socket.drain<void>().timeout(const Duration(seconds: 5));
    expect(upstream.calls, 1);
  });
}
