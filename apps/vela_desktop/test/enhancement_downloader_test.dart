import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/quality/enhancement_downloader.dart';
import 'package:vela_desktop/src/quality/windows_proxy_resolver.dart';

import 'loopback_download_client.dart';

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('vela_downloader_test_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  EnhancementComponent buildComponent(
    List<int> payload, {
    required String url,
    String id = 'animejanai_overlay',
    int? overrideSize,
    String? overrideSha,
  }) {
    final digest = sha256.convert(payload).toString();
    return EnhancementComponent(
      id: id,
      fileName: '$id.7z',
      bundleVersion: '3.12.5',
      componentVersion: '3.12.5',
      sizeBytes: overrideSize ?? payload.length,
      sha256: overrideSha ?? digest,
      digestStatus: EnhancementDigestStatus.verified,
      license: 'GPL-2.0',
      metadataUrl: 'https://github.com/the-database/mpv-AnimeJaNai',
      contentsNote: 'test component',
      downloadUrl: url,
      requiredForBase: true,
    );
  }

  test(
    'tampered mirror checksum cannot replace the independent package digest',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final seen = <Uri>[];
      final valid = sha256.convert([1]).toString();
      final forged = sha256.convert([2]).toString();
      server.listen((r) {
        r.response.write(
          '${seen.last.host == "github.com" ? valid : forged}  setup.exe',
        );
        r.response.close();
      });
      final downloader = EnhancementDownloader(
        cacheDir: tempDir.path,
        httpClientFactory: () => LoopbackDownloadClient(server, seen.add),
      );
      final uri = Uri.parse(
        'https://github.com/Moonhan2025/Vela-player/releases/download/v1.0.0/SHA256SUMS.txt',
      );
      final text = await downloader.readChecksums(
        uri,
        sources: DownloadSourcePreferences.defaults,
        proxy: ResolvedProxy.direct,
        cancelToken: DownloadCancelToken(),
        asset: 'setup.exe',
        packageDigest: valid,
      );
      expect(
        seen,
        DownloadMirrorRouter.buildCandidateUris(
          uri,
          DownloadSourcePreferences.defaults,
        ),
      );
      expect(text, '$valid  setup.exe');
    },
  );

  test('mirror setup budget covers slow headers; body uses read idle', () async {
    final defaults = EnhancementDownloader(cacheDir: tempDir.path);
    expect(defaults.mirrorTimeout, greaterThanOrEqualTo(const Duration(seconds: 12)));
    expect(defaults.readIdleTimeout, const Duration(seconds: 30));
  });

  for (final scenario in ['slow body', 'resume', 'early EOF', 'cancel retry']) {
    test('mirror transient $scenario stays on the same source', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final base = Uri.parse('http://127.0.0.1:${server.port}/');
      final token = DownloadCancelToken();
      final received = Completer<void>();
      final seen = <String>[];
      final hits = <DownloadHitSource>[];
      const bytes = [1, 2, 3, 4];
      final c = buildComponent(bytes, url: base.resolve('official').toString());
      final cancel = scenario == 'cancel retry';
      final d = EnhancementDownloader(
        cacheDir: tempDir.path,
        mirrorTimeout: const Duration(milliseconds: 150),
        readIdleTimeout: scenario == 'slow body'
            ? const Duration(seconds: 2)
            : const Duration(milliseconds: 200),
        retryBaseDelay: cancel ? const Duration(seconds: 5) : Duration.zero,
        progressMinBytes: 1,
      );
      server.listen((r) async {
        seen.add('${r.uri.path} ${r.headers.value('range')}');
        if (seen.length == 1) {
          r.response.bufferOutput = false;
          r.response.add(bytes.take(2).toList());
          await r.response.flush();
          if (scenario == 'early EOF') {
            await r.response.close();
            return;
          }
          if (scenario != 'slow body') return;
          await Future<void>.delayed(const Duration(milliseconds: 300));
          r.response.add(bytes.sublist(2));
        } else if (r.headers.value('range') == 'bytes=2-') {
          r.response.statusCode = HttpStatus.partialContent;
          r.response.headers.set('content-range', 'bytes 2-3/4');
          r.response.add(bytes.sublist(2));
        } else {
          r.response.add(bytes);
        }
        await r.response.close();
      });
      final task = d.downloadComponent(
        c,
        candidateUris: [base.resolve('mirror')],
        proxy: ResolvedProxy.direct,
        cancelToken: token,
        onSourceResolved: hits.add,
        onProgress: ({required receivedBytes, required totalBytes,
            required speedBytesPerSec, required resumed}) {
          if (receivedBytes == 2 && !received.isCompleted) received.complete();
        },
      );
      if (cancel) {
        final cancelled = expectLater(task.timeout(const Duration(seconds: 3)),
            throwsA(isA<EnhancementInstallerException>().having(
                (e) => e.errorCode, 'code', EnhancementDownloadErrorCode.cancelled)));
        await received.future.timeout(const Duration(seconds: 1));
        await Future<void>.delayed(const Duration(milliseconds: 450));
        token.cancel();
        await cancelled;
        expect(hits, isEmpty);
        expect(await File(d.partArchivePath(c)).readAsBytes(), [1, 2]);
      } else {
        expect(await File(await task).readAsBytes(), bytes);
        expect(hits, [DownloadHitSource.mirror]);
      }
      expect(seen, [
        '/mirror null',
        if (scenario == 'resume' || scenario == 'early EOF') '/mirror bytes=2-',
      ]);
    });
  }

  for (final failure in [
    'headers',
    'body',
    'status',
    'tamper',
    'ok',
    'cancel',
  ]) {
    test('mirror $failure validates bytes and isolates fallback', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final token = DownloadCancelToken();
      final seen = <String>[];
      final payload = [1, 2, 3, 4];
      final base = Uri.parse(
        'http://${server.address.address}:${server.port}/',
      );
      final component = buildComponent(
        payload,
        url: base.resolve('official').toString(),
      );
      final downloader = EnhancementDownloader(
        cacheDir: tempDir.path,
        mirrorTimeout: const Duration(milliseconds: 150),
        readIdleTimeout: const Duration(milliseconds: 200),
        retryBaseDelay: Duration.zero,
      );
      server.listen((r) async {
        seen.add(r.uri.path);
        if (r.uri.path == '/mirror') {
          switch (failure) {
            case 'headers':
              return;
            case 'body':
              r.response.add([9]);
              await r.response.flush();
              return;
            case 'cancel':
              token.cancel();
              return;
            case 'status':
              r.response.statusCode = 503;
            case 'tamper':
              r.response.add([9, 9, 9, 9]);
            default:
              r.response.add(payload);
          }
        } else {
          expect(r.headers.value('range'), isNull);
          expect(
            File(downloader.partArchivePath(component)).existsSync(),
            isFalse,
          );
          r.response.add(payload);
        }
        await r.response.close();
      });
      final hits = <DownloadHitSource>[];
      final task = downloader.downloadComponent(
        component,
        candidateUris: [base.resolve('mirror')],
        onSourceResolved: hits.add,
        proxy: ResolvedProxy.direct,
        cancelToken: token,
        onProgress: ({
          required receivedBytes,
          required totalBytes,
          required speedBytesPerSec,
          required resumed,
        }) {},
      );
      if (failure == 'cancel') {
        await expectLater(task, throwsA(isA<EnhancementInstallerException>()));
        expect(hits, isEmpty);
      } else {
        expect(
          await File(await task.timeout(const Duration(seconds: 3)))
              .readAsBytes(),
          payload,
        );
        expect(hits, [
          failure == 'ok'
              ? DownloadHitSource.mirror
              : DownloadHitSource.officialDirect,
        ]);
      }
      expect(seen, [
        '/mirror',
        if (['headers', 'body', 'status'].contains(failure)) '/mirror',
        if (failure != 'ok' && failure != 'cancel') '/official',
      ]);
    });
  }

  for (final saved in ['mirror2', 'official', 'removed']) {
    test('restore a partial from $saved only if its exact source is still allowed', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final base = Uri.parse('http://127.0.0.1:${server.port}/');
      const bytes = [1, 2, 3, 4];
      final c = buildComponent(bytes, url: base.resolve('official').toString());
      final d = EnhancementDownloader(cacheDir: tempDir.path);
      await File(d.partArchivePath(c)).writeAsBytes(bytes.take(2).toList());
      await File(d.metaPath(c)).writeAsString(jsonEncode({
        'sourceId': sha256.convert(utf8.encode(base.resolve(saved).toString())).toString(),
      }));
      final requests = <String>[];
      server.listen((r) async {
        final range = r.headers.value('range');
        requests.add('${r.uri.path} $range');
        if (range == 'bytes=2-') {
          r.response.statusCode = HttpStatus.partialContent;
          r.response.headers.set('content-range', 'bytes 2-3/4');
          r.response.add(bytes.sublist(2));
        } else {
          r.response.add(bytes);
        }
        await r.response.close();
      });
      final file = await d.downloadComponent(
        c,
        candidateUris: [base.resolve('mirror1'), base.resolve('mirror2')],
        proxy: ResolvedProxy.direct,
        cancelToken: DownloadCancelToken(),
        onProgress: ({required receivedBytes, required totalBytes, required speedBytesPerSec, required resumed}) {},
      );
      expect(await File(file).readAsBytes(), bytes);
      expect(requests, [saved == 'removed' ? '/mirror1 null' : '/$saved bytes=2-']);
    });
  }

  test('official metadata refuses redirects to a different local service', () async {
    final a = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final b = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => a.close(force: true));
    addTearDown(() => b.close(force: true));
    var leaked = false;
    a.listen((r) => r.response.redirect(Uri.parse('http://127.0.0.1:${b.port}/sums')));
    b.listen((r) {
      leaked = true;
      r.response.close();
    });
    await expectLater(EnhancementDownloader(cacheDir: tempDir.path).readSmallText(
      Uri.parse('http://127.0.0.1:${a.port}/sums'),
      proxy: ResolvedProxy.direct, cancelToken: DownloadCancelToken(),
    ), throwsA(isA<EnhancementInstallerException>()));
    expect(leaked, isFalse);
  });

  test('mirror cannot resume an official partial and cache cancellation publishes no hit', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final base = Uri.parse('http://127.0.0.1:${server.port}/');
    const bytes = [1,2,3,4];
    final c = buildComponent(bytes, url: base.resolve('official').toString());
    final d = EnhancementDownloader(cacheDir: tempDir.path);
    await File(d.partArchivePath(c)).writeAsBytes([9,9]);
    final ranges = <String?>[];
    server.listen((r) {
      ranges.add(r.headers.value('range'));
      r.response.add(bytes);
      r.response.close();
    });
    final hits = <DownloadHitSource>[];
    Future<String> run(DownloadCancelToken token, bool cancel) => d.downloadComponent(
      c, candidateUris: [base.resolve('mirror')], proxy: ResolvedProxy.direct,
      cancelToken: token, onSourceResolved: hits.add,
      onProgress: ({required receivedBytes, required totalBytes, required speedBytesPerSec, required resumed}) {
        if (cancel) token.cancel();
      },
    );
    await run(DownloadCancelToken(), false);
    await expectLater(run(DownloadCancelToken(), true), throwsA(isA<EnhancementInstallerException>()));
    expect(hits, [DownloadHitSource.mirror]);
    expect(ranges, [null]);
  });

  group('EnhancementDownloader', () {
    test(
      'follows 302 redirect preserving Range header and resumes .part',
      () async {
        final payload = Uint8List.fromList(
          List<int>.generate(64 * 1024, (i) => (i * 17 + 3) & 0xFF),
        );
        final seenRanges = <String?>[];
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(server.close);

        server.listen((request) async {
          if (request.uri.path == '/releases/download/asset.7z') {
            seenRanges.add(request.headers.value(HttpHeaders.rangeHeader));
            request.response.statusCode = HttpStatus.found;
            request.response.headers.set(
              HttpHeaders.locationHeader,
              '/cdn/asset.7z',
            );
            await request.response.close();
            return;
          }
          if (request.uri.path == '/cdn/asset.7z') {
            final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
            seenRanges.add(rangeHeader);
            request.response.headers.set(HttpHeaders.etagHeader, '"v1-etag"');
            if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
              final start = int.parse(
                rangeHeader.substring('bytes='.length, rangeHeader.length - 1),
              );
              request.response.statusCode = HttpStatus.partialContent;
              request.response.headers.set(
                HttpHeaders.contentRangeHeader,
                'bytes $start-${payload.length - 1}/${payload.length}',
              );
              request.response.add(payload.sublist(start));
            } else {
              request.response.statusCode = HttpStatus.ok;
              request.response.add(payload);
            }
            await request.response.close();
            return;
          }
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
        });

        final baseUrl = 'http://${server.address.address}:${server.port}';
        final component = buildComponent(
          payload,
          url: '$baseUrl/releases/download/asset.7z',
        );
        final downloader = EnhancementDownloader(
          cacheDir: p.join(tempDir.path, 'cache'),
          progressInterval: Duration.zero,
        );

        // Seed an intact partial `.part` (simulating a paused/failed transfer).
        final partFile = File(downloader.partArchivePath(component));
        await partFile.parent.create(recursive: true);
        const splitOffset = 16 * 1024;
        await partFile.writeAsBytes(payload.sublist(0, splitOffset));
        await File(downloader.metaPath(component)).writeAsString(
          jsonEncode(<String, String>{'etag': '"v1-etag"', 'lastModified': ''}),
        );

        var sawResumed = false;
        final outPath = await downloader.downloadComponent(
          component,
          proxy: ResolvedProxy.direct,
          cancelToken: DownloadCancelToken(),
          onProgress:
              ({
                required int receivedBytes,
                required int totalBytes,
                required int speedBytesPerSec,
                required bool resumed,
              }) {
                if (resumed) sawResumed = true;
              },
        );

        expect(sawResumed, isTrue);
        // Both the redirect hop and the target CDN hop must carry Range.
        expect(seenRanges, <String?>[
          'bytes=$splitOffset-',
          'bytes=$splitOffset-',
        ]);
        expect(File(outPath).readAsBytesSync(), payload);
        expect(partFile.existsSync(), isFalse);
        expect(File(downloader.metaPath(component)).existsSync(), isFalse);
      },
    );

    test('pause preserves .part and resume finishes cleanly', () async {
      final payload = Uint8List.fromList(
        List<int>.generate(4096, (i) => i & 0xFF),
      );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);

      final firstHalfSent = Completer<void>();
      server.listen((request) async {
        final range = request.headers.value(HttpHeaders.rangeHeader);
        if (range == null) {
          request.response.statusCode = HttpStatus.ok;
          request.response.headers.set(HttpHeaders.etagHeader, '"pause-etag"');
          request.response.add(payload.sublist(0, 1024));
          await request.response.flush();
          if (!firstHalfSent.isCompleted) firstHalfSent.complete();
          // Hold the socket open until the client aborts on pause.
          await Future<void>.delayed(const Duration(seconds: 2));
          try {
            await request.response.close();
          } catch (_) {}
        } else {
          final start = int.parse(
            range.substring('bytes='.length, range.length - 1),
          );
          request.response.statusCode = HttpStatus.partialContent;
          request.response.headers.set(HttpHeaders.etagHeader, '"pause-etag"');
          request.response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $start-${payload.length - 1}/${payload.length}',
          );
          request.response.add(payload.sublist(start));
          await request.response.close();
        }
      });

      final component = buildComponent(
        payload,
        url: 'http://${server.address.address}:${server.port}/file.7z',
      );
      final downloader = EnhancementDownloader(
        cacheDir: p.join(tempDir.path, 'cache'),
        progressInterval: Duration.zero,
      );

      final pauseToken = DownloadCancelToken();
      final clientReceivedFirstChunk = Completer<void>();
      final downloadFuture = downloader.downloadComponent(
        component,
        proxy: ResolvedProxy.direct,
        cancelToken: pauseToken,
        onProgress:
            ({
              required int receivedBytes,
              required int totalBytes,
              required int speedBytesPerSec,
              required bool resumed,
            }) {
              if (receivedBytes > 0 && !clientReceivedFirstChunk.isCompleted) {
                clientReceivedFirstChunk.complete();
              }
            },
      );

      await firstHalfSent.future;
      await clientReceivedFirstChunk.future;
      pauseToken.pause();

      await expectLater(
        downloadFuture,
        throwsA(
          isA<EnhancementInstallerException>().having(
            (e) => e.isPause,
            'isPause',
            isTrue,
          ),
        ),
      );

      final partFile = File(downloader.partArchivePath(component));
      expect(partFile.existsSync(), isTrue);
      expect(partFile.lengthSync(), greaterThan(0));
      expect(partFile.lengthSync(), lessThan(payload.length));

      final resumedPath = await downloader.downloadComponent(
        component,
        proxy: ResolvedProxy.direct,
        cancelToken: DownloadCancelToken(),
        onProgress: ({
          required int receivedBytes,
          required int totalBytes,
          required int speedBytesPerSec,
          required bool resumed,
        }) {},
      );
      expect(File(resumedPath).readAsBytesSync(), payload);
    });

    test(
      '200 fallback and ETag mismatch both truncate .part and restart from 0',
      () async {
        final payload = utf8.encode(
          'hello-vela-managed-runtime-payload-123456',
        );
        var mode = '200_ignore_range';
        var requests = 0;

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(server.close);

        server.listen((request) async {
          requests++;
          if (mode == '200_ignore_range') {
            request.response.statusCode = HttpStatus.ok;
            request.response.add(payload);
            await request.response.close();
            return;
          }
          // mode == 'etag_mismatch'
          final range = request.headers.value(HttpHeaders.rangeHeader);
          if (range != null) {
            request.response.statusCode = HttpStatus.partialContent;
            request.response.headers.set(HttpHeaders.etagHeader, '"new-etag"');
            request.response.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes 10-${payload.length - 1}/${payload.length}',
            );
            request.response.add(payload.sublist(10));
          } else {
            request.response.statusCode = HttpStatus.ok;
            request.response.headers.set(HttpHeaders.etagHeader, '"new-etag"');
            request.response.add(payload);
          }
          await request.response.close();
        });

        final component = buildComponent(
          payload,
          url: 'http://${server.address.address}:${server.port}/pkg.7z',
        );
        final downloader = EnhancementDownloader(
          cacheDir: p.join(tempDir.path, 'cache1'),
        );
        final partFile = File(downloader.partArchivePath(component));
        await partFile.parent.create(recursive: true);
        await partFile.writeAsBytes(<int>[99, 99, 99, 99]);

        final out1 = await downloader.downloadComponent(
          component,
          proxy: ResolvedProxy.direct,
          cancelToken: DownloadCancelToken(),
          onProgress: ({
            required int receivedBytes,
            required int totalBytes,
            required int speedBytesPerSec,
            required bool resumed,
          }) {},
        );
        expect(File(out1).readAsBytesSync(), payload);

        // Now test ETag mismatch reset.
        mode = 'etag_mismatch';
        requests = 0;
        final downloader2 = EnhancementDownloader(
          cacheDir: p.join(tempDir.path, 'cache2'),
        );
        final part2 = File(downloader2.partArchivePath(component));
        await part2.parent.create(recursive: true);
        await part2.writeAsBytes(List<int>.filled(10, 0));
        await File(downloader2.metaPath(component)).writeAsString(
          jsonEncode(<String, String>{
            'etag': '"old-etag"',
            'lastModified': '',
          }),
        );

        final out2 = await downloader2.downloadComponent(
          component,
          proxy: ResolvedProxy.direct,
          cancelToken: DownloadCancelToken(),
          onProgress: ({
            required int receivedBytes,
            required int totalBytes,
            required int speedBytesPerSec,
            required bool resumed,
          }) {},
        );
        expect(requests, 2);
        expect(File(out2).readAsBytesSync(), payload);
      },
    );

    test(
      'SHA-256 mismatch deletes corrupt .part and fails with digestMismatch',
      () async {
        final payload = utf8.encode('corrupted-archive-bytes');
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(server.close);

        server.listen((request) async {
          request.response.statusCode = HttpStatus.ok;
          request.response.add(payload);
          await request.response.close();
        });

        final component = buildComponent(
          payload,
          url: 'http://${server.address.address}:${server.port}/bad.7z',
          overrideSha: List<String>.filled(64, 'a').join(),
        );
        final downloader = EnhancementDownloader(
          cacheDir: p.join(tempDir.path, 'cache'),
        );

        await expectLater(
          downloader.downloadComponent(
            component,
            proxy: ResolvedProxy.direct,
            cancelToken: DownloadCancelToken(),
            onProgress: ({
              required int receivedBytes,
              required int totalBytes,
              required int speedBytesPerSec,
              required bool resumed,
            }) {},
          ),
          throwsA(
            isA<EnhancementInstallerException>().having(
              (e) => e.errorCode,
              'errorCode',
              EnhancementDownloadErrorCode.digestMismatch,
            ),
          ),
        );
        expect(
          File(downloader.partArchivePath(component)).existsSync(),
          isFalse,
        );
        expect(
          File(downloader.finalArchivePath(component)).existsSync(),
          isFalse,
        );
      },
    );

    test(
      'uses sliding-window TransferRateWindow rather than cumulative average',
      () async {
        // Burst 128 KB immediately, then stream 4 KB chunks every 120ms so the
        // initial burst ages out of the 300ms sliding window while cumulative
        // average stays much higher.
        final burst = Uint8List(128 * 1024);
        final slowChunk = Uint8List(4 * 1024);
        final payload = Uint8List.fromList(<int>[
          ...burst,
          ...slowChunk,
          ...slowChunk,
          ...slowChunk,
          ...slowChunk,
        ]);
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(server.close);

        server.listen((request) async {
          request.response.statusCode = HttpStatus.ok;
          request.response.bufferOutput = false;
          request.response.contentLength = payload.length;
          request.response.add(burst);
          await request.response.flush();
          for (var i = 0; i < 4; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 120));
            request.response.add(slowChunk);
            await request.response.flush();
          }
          await request.response.close();
        });

        final component = buildComponent(
          payload,
          url: 'http://${server.address.address}:${server.port}/windowed.7z',
        );
        final downloader = EnhancementDownloader(
          cacheDir: p.join(tempDir.path, 'cache_window'),
          progressInterval: Duration.zero,
          rateWindowMs: 300,
        );

        final speeds = <int>[];
        await downloader.downloadComponent(
          component,
          proxy: ResolvedProxy.direct,
          cancelToken: DownloadCancelToken(),
          onProgress:
              ({
                required int receivedBytes,
                required int totalBytes,
                required int speedBytesPerSec,
                required bool resumed,
              }) {
                speeds.add(speedBytesPerSec);
              },
        );

        expect(speeds.length, greaterThanOrEqualTo(4));
        // Cumulative average at end is ~144KB / 0.48s ~= 300 KB/s, while the
        // 300ms sliding window over recent 4KB/120ms chunks is ~34 KB/s.
        expect(speeds.last, greaterThan(0));
        expect(speeds.last, lessThan(120 * 1024));
      },
    );
  });
}
