import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/quality/enhancement_downloader.dart';
import 'package:vela_desktop/src/quality/windows_proxy_resolver.dart';

import '../../loopback_download_client.dart';

const mib = 1024 * 1024;
final bytes = Uint8List.fromList(List.generate(8 * mib, (i) => i % 251));
final digest = sha256.convert(bytes).toString();
final asset = Uri.https(
  'github.com',
  '/fixture/only/releases/download/tag/test.bin',
);
final routes = DownloadMirrorRouter.buildCandidateUris(
  asset,
  DownloadSourcePreferences.defaults,
);

class _Socket extends LoopbackDownloadClient {
  _Socket(this.host) : super(host.server, (_) {});
  final _Host host;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    final req = await super.getUrl(url);
    final route = routes.indexOf(url);
    expect(route, isNonNegative);
    req.headers.set('x-line', route);
    return req;
  }
}

class _Host {
  late HttpServer server;
  late Directory root;
  late EnhancementDownloader client;
  final requests = <String>[];
  final writes = <(int, bool)>[];
  final clock = Stopwatch();
  int probed = 0;
  File get part => File(p.join(root.path, 'test.bin.part'));

  Future<void> open(
    Future<void> Function(HttpResponse, int, int, bool) send,
  ) async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    root = await Directory.systemTemp.createTemp('adaptive-');
    client = EnhancementDownloader(
      cacheDir: root.path,
      httpClientFactory: () => _Socket(this),
      maxRetries: 0,
    );
    addTearDown(() async {
      await server.close(force: true);
      await root.delete(recursive: true);
    });
    server.listen((req) async {
      final line = int.parse(req.headers.value('x-line')!);
      final range = req.headers.value('range');
      final probe = range == 'bytes=0-131071';
      final offset = probe || range == null
          ? 0
          : int.parse(range.substring(6, range.length - 1));
      expect(req.headers.value('authorization'), isNull);
      expect(req.headers.value('if-range'), isNull);
      expect(req.headers.value('accept-encoding'), 'identity');
      requests.add('$line/${probe ? 'probe' : offset}');
      final out = req.response;
      out.bufferOutput = false;
      try {
        await send(out, line, offset, probe);
        await out.close();
      } on IOException {
        // Intentional cancellation, response rejection or change of writer.
      }
    });
  }

  Future<String> transfer(
    DownloadCancelToken token, {
    List<Uri>? choices,
    void Function(int)? tick,
    String? hash,
    bool component = false,
  }) {
    clock.start();
    void progress({
      required int receivedBytes,
      required int totalBytes,
      required int speedBytesPerSec,
      required bool resumed,
    }) {
      writes.add((receivedBytes, resumed));
      tick?.call(receivedBytes);
    }

    if (component) {
      return client.downloadComponent(
        EnhancementComponent(
          id: 'runtime',
          fileName: 'test.7z',
          bundleVersion: '1',
          componentVersion: '1',
          sizeBytes: bytes.length,
          sha256: hash ?? digest,
          digestStatus: EnhancementDigestStatus.verified,
          license: 'MIT',
          metadataUrl: 'https://example.invalid',
          contentsNote: 'synthetic',
          downloadUrl: asset.toString(),
          requiredForBase: true,
        ),
        proxy: ResolvedProxy.direct,
        cancelToken: token,
        candidateUris: choices ?? routes,
        onProgress: progress,
      );
    }
    return client.downloadFile(
      uri: asset,
      fileName: 'test.bin',
      sizeBytes: bytes.length,
      sha256Hex: hash ?? digest,
      proxy: ResolvedProxy.direct,
      cancelToken: token,
      candidateUris: choices ?? routes,
      onProgress: progress,
    );
  }
}

void main() {
  for (final mode in [
    'exact',
    'weak',
    'different',
    'missing',
    'unquoted',
    'malformed',
    'wildcard',
    'short',
    'wrongEnd',
    'wrongStart',
    'wrongTotal',
    '416',
    '200',
    'changed',
    'tampered',
    'lostMeta',
    'missingSource',
    'emptyMeta',
    'missingIdentity',
    'digest',
  ]) {
    test('paused mirror to official • $mode', () async {
      final f = _Host();
      final paused = DownloadCancelToken();
      await f.open((res, line, start, probe) async {
        expect(probe, isFalse);
        if (mode != 'missing' || line == 0) {
          res.headers.set('etag', switch (mode) {
            'weak' => 'W/"asset"',
            'different' when line != 0 => '"different"',
            'unquoted' => 'asset',
            'malformed' => '"a"b"',
            _ => '"asset"',
          });
        }
        if (line == 0) {
          res.contentLength = bytes.length;
          res.add(Uint8List.sublistView(bytes, 0, 512 * 1024));
          await res.flush();
          await Future<void>.delayed(const Duration(milliseconds: 70));
          res.add(Uint8List.sublistView(bytes, 512 * 1024));
          return;
        }
        expect(line, 2);
        if (start > 0 && mode == '416') {
          res.statusCode = 416;
          return;
        }
        if (start > 0 && mode == 'changed') {
          await f.part.writeAsBytes([1], mode: FileMode.append);
        }
        if (start > 0 && mode == 'tampered') {
          final raf = await f.part.open(mode: FileMode.append);
          await raf.setPosition(0);
          await raf.writeByte(222);
          await raf.close();
        }
        if (start > 0 && mode != '200') {
          res.statusCode = 206;
          final low = mode == 'wrongStart' ? start + 1 : start;
          final high = bytes.length - (mode == 'wrongEnd' ? 2 : 1);
          final total = mode == 'wildcard'
              ? '*'
              : bytes.length + (mode == 'wrongTotal' ? 1 : 0);
          res.headers.set('content-range', 'bytes $low-$high/$total');
        } else {
          start = 0;
        }
        final stop = bytes.length - (mode == 'short' && start > 0 ? 1 : 0);
        res.contentLength = stop - start;
        res.add(Uint8List.sublistView(bytes, start, stop));
      });
      await expectLater(
        f.transfer(
          paused,
          tick: (n) {
            if (n >= 262144) paused.pause();
          },
        ),
        throwsA(
          isA<EnhancementInstallerException>().having(
            (e) => e.isPause,
            'paused',
            true,
          ),
        ),
      );
      final cursor = await f.part.length();
      expect(cursor, inInclusiveRange(262144, 524288));
      if (mode == 'lostMeta') {
        await File(p.join(f.root.path, 'test.bin.meta.json')).delete();
      }
      if (['missingSource', 'emptyMeta', 'missingIdentity'].contains(mode)) {
        final meta = File(p.join(f.root.path, 'test.bin.meta.json'));
        final data = jsonDecode(await meta.readAsString()) as Map;
        if (mode == 'emptyMeta') {
          data.clear();
        } else {
          data.remove(mode == 'missingIdentity' ? 'identity' : 'sourceId');
        }
        await meta.writeAsString(jsonEncode(data));
      }
      f.writes.clear();
      final run = f.transfer(
        DownloadCancelToken(),
        choices: [asset],
        hash: mode == 'digest' ? '0' * 64 : null,
      );
      if (mode == 'digest') {
        await expectLater(
          run,
          throwsA(
            isA<EnhancementInstallerException>().having(
              (e) => e.errorCode,
              'integrity',
              EnhancementDownloadErrorCode.digestMismatch,
            ),
          ),
        );
        expect(File(p.join(f.root.path, 'test.bin')).existsSync(), isFalse);
      } else {
        expect(
          await sha256
              .bind(File(await run).openRead())
              .first
              .then((d) => d.toString()),
          digest,
        );
      }
      if (mode == 'exact') {
        expect(f.requests, ['0/0', '2/$cursor']);
        expect(f.writes.first, (cursor, true));
      } else {
        expect(f.writes.first, (0, false));
        expect(f.writes.any((e) => e.$2), isFalse);
        if ([
          'weak',
          'unquoted',
          'malformed',
          'lostMeta',
          'missingSource',
          'emptyMeta',
          'missingIdentity',
          'digest',
        ].contains(mode)) {
          expect(f.requests, ['0/0', '2/0']);
        }
      }
    });
  }
  for (final component in [false, true]) {
    for (final mode in [
      'sustain',
      'degrade',
      'reverse',
      'all-slow',
      'jitter',
      'near',
      'manual',
      'cancel-probe',
      'pause-probe',
      'manual-probe',
      'bad-digest',
      'disk',
      for (int i = 1; i <= 5; i++) 'healthy-$i',
    ]) {
      test('route budget $mode runtime=$component', () async {
        final f = _Host();
        late final part = component
            ? File(
                p.join(
                  f.root.path,
                  'runtime-${digest.substring(0, 8)}.7z.part',
                ),
              )
            : f.part;
        final token = DownloadCancelToken()
          ..routePreferences = DownloadSourcePreferences.defaults;
        final notices = <DownloadRouteNotice>[];
        final times = <int>[];
        var manual = false, checking = false, stopped = false;
        var repeated = 0;
        var probeCount = 0, inFlight = 0, peak = 0;
        var firstTransferred = 0, net = 0;
        final windows = <String>[];
        var markMs = 0, markBytes = 0;
        String? verified;
        final primary = mode == 'reverse' ? 1 : 0;
        final healthy = mode.startsWith('healthy-');
        final degrade = mode == 'degrade';
        final steady = ['sustain', 'reverse'].contains(mode);
        final interrupt = ['cancel-probe', 'pause-probe'].contains(mode);
        token.onRoute = (notice) {
          if (notices.isNotEmpty) {
            expect(notices.last.select?.call(2), isNot(true));
          }
          notices.add(notice);
          times.add(f.clock.elapsedMilliseconds);
          if (notice.reason == DownloadRouteReason.sampling &&
              notice.index >= 0) {
            checking = true;
            expect(notice.offset, firstTransferred);
            expect(times.last, greaterThanOrEqualTo(degrade ? 12000 : 8000));
          }
          if (notice.reason == DownloadRouteReason.slow) {
            expect(notice.index, 1 - primary);
            expect(notice.offset, firstTransferred);
            expect(
              notice.offset,
              greaterThanOrEqualTo(degrade ? 4 * mib : 200 * 1024),
            );
          }
        };
        await f.open((out, line, offset, probe) async {
          out.headers.set('etag', '"test"');
          if (probe) {
            expect(offset, 0);
            probeCount++;
            inFlight++;
            if (inFlight > peak) peak = inFlight;
            try {
              if (checking) {
                repeated++;
                if (mode == 'cancel-probe') token.cancel();
                if (mode == 'pause-probe') token.pause();
                if (mode == 'manual-probe' && !manual) {
                  manual = notices.last.select!(2);
                  expect(manual, isTrue);
                }
              }
              final fast = checking
                  ? (mode != 'all-slow' && line == 1 - primary)
                  : line == primary;
              if (!fast && mode != 'all-slow') {
                out.statusCode = 416;
                return;
              }
              out.statusCode = 206;
              out.contentLength = 131072;
              out.headers.set(
                'content-range',
                'bytes 0-131071/${bytes.length}',
              );
              await Future<void>.delayed(const Duration(milliseconds: 70));
              for (int j = 0; j < 131072 && !stopped; j += 16384) {
                out.add(Uint8List.sublistView(bytes, j, j + 16384));
                await out.flush();
                f.probed += 16384;
                if (j < 114688) {
                  await Future<void>.delayed(
                    Duration(milliseconds: fast ? 9 : 155),
                  );
                }
              }
            } finally {
              inFlight--;
            }
            return;
          }
          if (offset > 0) {
            expect(offset, firstTransferred);
            expect(line, isNot(primary));
            final path = part;
            expect(await path.length(), offset);
            out.statusCode = 206;
            out.headers.set(
              'content-range',
              'bytes $offset-${bytes.length - 1}/${bytes.length}',
            );
          }
          out.contentLength = bytes.length - offset;
          if (healthy || offset > 0) {
            await Future<void>.delayed(const Duration(milliseconds: 250));
          }
          for (int pos = offset; pos < bytes.length && !stopped;) {
            final slow =
                line == primary &&
                (steady ||
                    mode == 'all-slow' ||
                    mode.endsWith('-probe') ||
                    (degrade && pos >= 4 * mib) ||
                    (mode == 'jitter' && pos < 152 * 1024) ||
                    (mode == 'near' && pos >= bytes.length - 512 * 1024));
            final count = slow
                ? 4096
                : (degrade && line == primary ? 131072 : 262144);
            final end = (pos + count).clamp(0, bytes.length);
            out.add(Uint8List.sublistView(bytes, pos, end));
            await out.flush();
            pos = end;
            if (pos < bytes.length) {
              await Future<void>.delayed(
                Duration(
                  milliseconds: slow || healthy || degrade || steady ? 125 : 10,
                ),
              );
            }
          }
        });
        if (mode == 'disk') await Directory(part.path).create();
        final run = f.transfer(
          token,
          component: component,
          hash: mode == 'bad-digest' ? '0' * 64 : null,
          tick: (n) {
            final active = notices.last;
            if (active.index == primary) firstTransferred = n;
            net = n;
            final now = f.clock.elapsedMilliseconds;
            if (active.index == primary && now - markMs >= 4000) {
              final rate = ((n - markBytes) * 1000 / (now - markMs) / 1024)
                  .toStringAsFixed(1);
              windows.add('$now ms $n B $rate KiB/s');
              markMs = now;
              markBytes = n;
            }
            if (mode == 'manual' && n >= 262144 && !manual) {
              expect(active.select!(-1), isFalse);
              expect(active.select!(3), isFalse);
              expect(active.select!(primary), isFalse);
              manual = active.select!(2);
              expect(manual, isTrue);
              expect(active.select!(1), isFalse);
            }
            if ((mode == 'all-slow' &&
                    checking &&
                    active.reason != DownloadRouteReason.sampling) ||
                (mode == 'near' && n >= bytes.length - 176 * 1024)) {
              token.cancel();
            }
          },
        );
        try {
          if (interrupt || mode == 'all-slow' || mode == 'near') {
            await expectLater(
              run,
              throwsA(
                isA<EnhancementInstallerException>()
                    .having(
                      (e) => e.errorCode,
                      'cancelled',
                      EnhancementDownloadErrorCode.cancelled,
                    )
                    .having((e) => e.isPause, 'pause', mode == 'pause-probe'),
              ),
            );
            expect(await part.length(), net);
            expect(f.requests.where((s) => !s.endsWith('/probe')), ['0/0']);
            if (interrupt) expect(repeated, greaterThanOrEqualTo(1));
            if (mode == 'all-slow') expect(repeated, 2);
          } else if (mode == 'disk') {
            await expectLater(run, throwsA(isA<FileSystemException>()));
            expect(File(p.join(f.root.path, 'test.bin')).existsSync(), isFalse);
          } else if (mode == 'bad-digest') {
            await expectLater(
              run,
              throwsA(
                isA<EnhancementInstallerException>().having(
                  (e) => e.errorCode,
                  'digest',
                  EnhancementDownloadErrorCode.digestMismatch,
                ),
              ),
            );
            expect(File(p.join(f.root.path, 'test.bin')).existsSync(), isFalse);
          } else {
            final file = File(await run);
            f.clock.stop();
            expect(await file.length(), bytes.length);
            expect(
              (await sha256.bind(file.openRead()).first).toString(),
              digest,
            );
            verified = digest;
            expect(net, bytes.length);
            expect(f.clock.elapsedMilliseconds, lessThan(60000));
            if (steady || degrade) {
              expect(
                f.clock.elapsedMilliseconds,
                lessThan((component ? 24396 : 24382) - 386),
              );
            }
            if (steady || degrade || manual) {
              expect(f.requests.where((s) => !s.endsWith('/probe')), [
                '$primary/0',
                '${manual ? 2 : 1 - primary}/$firstTransferred',
              ]);
              expect(
                notices.last.reason,
                manual ? DownloadRouteReason.manual : DownloadRouteReason.slow,
              );
              expect(f.writes.last.$2, isTrue);
            } else {
              expect(f.requests.where((s) => !s.endsWith('/probe')), ['0/0']);
            }
            if (mode.startsWith('manual')) expect(manual, isTrue);
          }
          if (mode == 'disk' || mode == 'bad-digest') {
            expect(
              f.root.listSync().whereType<File>().where(
                (file) =>
                    file.path.endsWith('.7z') || file.path.endsWith('.bin'),
              ),
              isEmpty,
            );
          }
          for (final event in notices) {
            expect(event.select?.call(event.index == 0 ? 1 : 0), isNot(true));
          }
          expect(peak, lessThanOrEqualTo(2));
          expect(probeCount, lessThanOrEqualTo(6));
          expect(f.probed, lessThanOrEqualTo(6 * 131072));
          if (mode == 'jitter' || mode == 'near' || healthy) {
            expect(repeated, 0);
          }
        } finally {
          stopped = true;
          // ignore: avoid_print
          print(
            'case=$mode runtime=$component elapsedMs=${f.clock.elapsedMilliseconds} net=$net probes=$probeCount probeBytes=${f.probed} peak=$peak requests=${f.requests} events=${notices.map((e) => e.reason.name).toList()} at=$times windows=$windows verified=$verified',
          );
        }
      }, timeout: const Timeout(Duration(seconds: 65)));
    }
  }
}
