import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/playback/libmpv_thumbnail_worker.dart';
import 'package:vela_desktop/src/playback/thumbnail_preview_service.dart';

final class _FakeThumbnailFrameDecoder implements ThumbnailFrameDecoder {
  final List<String> openedLocators = <String>[];
  final List<Duration> decodedPositions = <Duration>[];
  int closeCount = 0;
  int disposeCount = 0;

  bool throwOnOpen = false;
  bool returnFalseOnOpen = false;
  int failOpenCount = 0;
  bool throwOnDecode = false;
  bool throwOnClose = false;
  bool throwOnDispose = false;
  bool returnNullFrame = false;
  bool simulateWorkerExitOnDecode = false;
  int? overrideFrameLength;
  bool _open = false;

  Future<void> Function(Duration position)? onDecodeHook;

  @override
  bool get isOpen => _open;

  @override
  Future<bool> open(String locator) async {
    openedLocators.add(locator);
    if (throwOnOpen) {
      _open = false;
      throw StateError('simulated open error');
    }
    if (failOpenCount > 0) {
      failOpenCount--;
      _open = false;
      return false;
    }
    if (returnFalseOnOpen) {
      _open = false;
      return false;
    }
    _open = true;
    return true;
  }

  @override
  Future<Uint8List?> decodeFrameAt(
    Duration position, {
    required int width,
    required int height,
  }) async {
    decodedPositions.add(position);
    final hook = onDecodeHook;
    if (hook != null) {
      await hook(position);
    }
    if (simulateWorkerExitOnDecode) {
      simulateWorkerExitOnDecode = false;
      _open = false;
      return null;
    }
    if (throwOnDecode) {
      throw StateError('simulated decode error');
    }
    if (returnNullFrame) {
      return null;
    }
    final byteCount = overrideFrameLength ?? (width * height * 4);
    final bytes = Uint8List(byteCount);
    final marker = position.inSeconds & 0xFF;
    for (var i = 0; i < byteCount; i += 4) {
      bytes[i] = marker;
      if (i + 3 < byteCount) {
        bytes[i + 3] = 0xFF;
      }
    }
    return bytes;
  }

  @override
  Future<void> close() async {
    _open = false;
    closeCount++;
    if (throwOnClose) {
      throw StateError('simulated close error');
    }
  }

  @override
  Future<void> dispose() async {
    _open = false;
    disposeCount++;
    if (throwOnDispose) {
      throw StateError('simulated dispose error');
    }
  }
}

void main() {
  group('DefaultThumbnailPreviewService', () {
    test('debounces rapid scrubs and coalesces with latest-wins', () async {
      final decoder = _FakeThumbnailFrameDecoder();
      final service = DefaultThumbnailPreviewService(
        decoder: decoder,
        width: 16,
        height: 9,
        debounceDuration: const Duration(milliseconds: 30),
        bucketSeconds: 2,
      );
      addTearDown(service.dispose);

      await service.setMediaSource(r'C:\videos\ep01.mkv');

      final f1 = service.requestThumbnail(const Duration(seconds: 10));
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final f2 = service.requestThumbnail(const Duration(seconds: 20));
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final f3 = service.requestThumbnail(const Duration(seconds: 31));

      expect(await f1, isNull);
      expect(await f2, isNull);
      final r3 = await f3;
      expect(r3, isNotNull);
      expect(r3!.bucketSeconds, 30);
      expect(r3.width, 16);
      expect(r3.height, 9);
      expect(r3.rgbaBytes.length, 16 * 9 * 4);
      expect(decoder.decodedPositions, <Duration>[const Duration(seconds: 30)]);
    });

    test(
      'single-slot coalesces without backlog while a decode is in-flight',
      () async {
        final decoder = _FakeThumbnailFrameDecoder();
        final firstDecodeGate = Completer<void>();
        var decodeCall = 0;
        decoder.onDecodeHook = (_) async {
          decodeCall++;
          if (decodeCall == 1) {
            await firstDecodeGate.future;
          }
        };

        final service = DefaultThumbnailPreviewService(
          decoder: decoder,
          width: 8,
          height: 8,
          debounceDuration: const Duration(milliseconds: 15),
          bucketSeconds: 2,
        );
        addTearDown(service.dispose);

        await service.setMediaSource(r'C:\videos\ep01.mkv');

        final f1 = service.requestThumbnail(const Duration(seconds: 10));
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(decoder.decodedPositions, <Duration>[
          const Duration(seconds: 10),
        ]);

        // While 10s is still decoding, scrub rapidly across 20s -> 40s.
        final f2 = service.requestThumbnail(const Duration(seconds: 20));
        await Future<void>.delayed(const Duration(milliseconds: 25));
        final f3 = service.requestThumbnail(const Duration(seconds: 40));
        await Future<void>.delayed(const Duration(milliseconds: 25));

        // Release the in-flight 10s decode.
        firstDecodeGate.complete();

        expect(await f1, isNull);
        expect(await f2, isNull);
        final r3 = await f3;
        expect(r3, isNotNull);
        expect(r3!.bucketSeconds, 40);
        // Only 10s and 40s were ever decoded; 20s was dropped cleanly.
        expect(decoder.decodedPositions, <Duration>[
          const Duration(seconds: 10),
          const Duration(seconds: 40),
        ]);
      },
    );

    test('hits bucketed LRU cache immediately and evicts oldest entry', () async {
      final decoder = _FakeThumbnailFrameDecoder();
      final service = DefaultThumbnailPreviewService(
        decoder: decoder,
        width: 8,
        height: 8,
        debounceDuration: const Duration(milliseconds: 10),
        bucketSeconds: 2,
        maxCacheEntries: 2,
      );
      addTearDown(service.dispose);

      await service.setMediaSource(r'C:\videos\ep01.mkv');

      // Populate bucket 0 and bucket 2.
      final r0 = await service.requestThumbnail(
        const Duration(seconds: 1, milliseconds: 400),
      );
      expect(r0?.bucketSeconds, 0);

      final r2 = await service.requestThumbnail(const Duration(seconds: 2));
      expect(r2?.bucketSeconds, 2);

      // Touch bucket 0 again (instant cache hit, refreshes LRU order).
      final r0Hit = await service.requestThumbnail(
        const Duration(milliseconds: 800),
      );
      expect(r0Hit?.bucketSeconds, 0);
      expect(decoder.decodedPositions.length, 2);

      // Populate bucket 4 -> must evict bucket 2 (least recently used), keeping 0 and 4.
      final r4 = await service.requestThumbnail(const Duration(seconds: 4));
      expect(r4?.bucketSeconds, 4);
      expect(decoder.decodedPositions.length, 3);

      // Bucket 0 must still hit cache without decoding.
      final r0StillCached = await service.requestThumbnail(Duration.zero);
      expect(r0StillCached?.bucketSeconds, 0);
      expect(decoder.decodedPositions.length, 3);

      // Bucket 2 was evicted and must re-decode.
      final r2Miss = await service.requestThumbnail(const Duration(seconds: 3));
      expect(r2Miss?.bucketSeconds, 2);
      expect(decoder.decodedPositions.length, 4);
    });

    test('uses adaptive 1s buckets under 10m and 2s for longer videos', () async {
      final decoder = _FakeThumbnailFrameDecoder();
      final service = DefaultThumbnailPreviewService(
        decoder: decoder,
        width: 8,
        height: 8,
        debounceDuration: const Duration(milliseconds: 10),
      );
      addTearDown(service.dispose);

      await service.setMediaSource(
        r'C:\videos\op.mkv',
        duration: const Duration(minutes: 4),
      );
      expect(service.bucketSeconds, 1);
      final shortRes = await service.requestThumbnail(
        const Duration(seconds: 15),
      );
      expect(shortRes?.bucketSeconds, 15);

      final defaultService = DefaultThumbnailPreviewService(decoder: decoder);
      addTearDown(defaultService.dispose);
      expect(defaultService.width, 168);
      expect(defaultService.height, 94);

      await service.setMediaSource(
        r'C:\videos\ep01.mkv',
        duration: const Duration(minutes: 24),
      );
      expect(service.bucketSeconds, 2);
      expect(service.scrubBucketSeconds, 1);
      final longRes = await service.requestThumbnail(
        const Duration(seconds: 15),
      );
      expect(longRes?.bucketSeconds, 14);
      final scrubRes = await service.requestScrubThumbnail(
        const Duration(seconds: 15),
      );
      expect(scrubRes?.bucketSeconds, 15);
    });

    test(
      'setMediaSource episode switch and null close invalidate in-flight results, clear cache, and close decoder',
      () async {
        final decoder = _FakeThumbnailFrameDecoder();
        final gate = Completer<void>();
        var blockFirst = true;
        decoder.onDecodeHook = (_) async {
          if (blockFirst) {
            blockFirst = false;
            await gate.future;
          }
        };

        final service = DefaultThumbnailPreviewService(
          decoder: decoder,
          width: 8,
          height: 8,
          debounceDuration: const Duration(milliseconds: 10),
          bucketSeconds: 2,
        );
        addTearDown(service.dispose);

        await service.setMediaSource(r'C:\videos\ep01.mkv');
        final inFlight = service.requestThumbnail(const Duration(seconds: 6));
        await Future<void>.delayed(const Duration(milliseconds: 25));

        // Switch episode while ep01 decode is still running.
        await service.setMediaSource(r'C:\videos\ep02.mkv');
        gate.complete();

        expect(await inFlight, isNull);
        expect(decoder.closeCount, greaterThanOrEqualTo(1));

        // Bucket 6 must NOT be cached from ep01; ep02 must open and decode fresh.
        final ep2Res = await service.requestThumbnail(const Duration(seconds: 6));
        expect(ep2Res?.bucketSeconds, 6);
        expect(decoder.openedLocators, <String>[
          r'C:\videos\ep01.mkv',
          r'C:\videos\ep02.mkv',
        ]);

        // Closing source with null clears cache and closes decoder.
        final closesBeforeNull = decoder.closeCount;
        await service.setMediaSource(null);
        expect(decoder.closeCount, greaterThan(closesBeforeNull));
        expect(
          await service.requestThumbnail(const Duration(seconds: 6)),
          isNull,
        );
      },
    );

    test('cancelPending cancels debounced requests cleanly', () async {
      final decoder = _FakeThumbnailFrameDecoder();
      final service = DefaultThumbnailPreviewService(
        decoder: decoder,
        width: 8,
        height: 8,
        debounceDuration: const Duration(milliseconds: 40),
      );
      addTearDown(service.dispose);

      await service.setMediaSource(r'C:\videos\ep01.mkv');
      final pending = service.requestThumbnail(const Duration(seconds: 12));
      service.cancelPending();

      expect(await pending, isNull);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(decoder.decodedPositions, isEmpty);
    });

    test(
      'is 100% fail-open on remote URIs, empty paths, and decoder errors',
      () async {
        final decoder = _FakeThumbnailFrameDecoder();
        final service = DefaultThumbnailPreviewService(
          decoder: decoder,
          width: 8,
          height: 8,
          debounceDuration: const Duration(milliseconds: 10),
        );
        addTearDown(service.dispose);

        // Non-local HTTP/HTTPS/RTSP URIs fail-open without touching decoder.
        for (final remote in <String>[
          'https://cdn.example.com/ep01.mp4',
          'http://127.0.0.1:8080/stream.m3u8',
          'rtsp://192.168.1.10/live',
          '',
          '   ',
        ]) {
          await service.setMediaSource(remote);
          expect(
            await service.requestThumbnail(const Duration(seconds: 10)),
            isNull,
          );
        }
        expect(decoder.openedLocators, isEmpty);

        // file:// URI is accepted as local.
        await service.setMediaSource('file:///C:/videos/ep01.mkv');
        final fileRes = await service.requestThumbnail(
          const Duration(seconds: 4),
        );
        expect(fileRes, isNotNull);
        expect(decoder.openedLocators, hasLength(1));

        // Decoder open throwing fails-open.
        decoder.throwOnOpen = true;
        await service.setMediaSource(r'C:\videos\broken_open.mkv');
        expect(
          await service.requestThumbnail(const Duration(seconds: 2)),
          isNull,
        );
        decoder.throwOnOpen = false;

        // Decoder decode throwing fails-open.
        decoder.throwOnDecode = true;
        await service.setMediaSource(r'C:\videos\broken_decode.mkv');
        expect(
          await service.requestThumbnail(const Duration(seconds: 2)),
          isNull,
        );
        decoder.throwOnDecode = false;

        // Decoder returning null or mismatched byte length fails-open.
        decoder.returnNullFrame = true;
        expect(
          await service.requestThumbnail(const Duration(seconds: 4)),
          isNull,
        );
        decoder.returnNullFrame = false;

        decoder.overrideFrameLength = 12;
        expect(
          await service.requestThumbnail(const Duration(seconds: 6)),
          isNull,
        );
      },
    );

    test(
      'idle timeout closes decoder handle and next request lazily re-opens',
      () async {
        final decoder = _FakeThumbnailFrameDecoder();
        final service = DefaultThumbnailPreviewService(
          decoder: decoder,
          width: 8,
          height: 8,
          debounceDuration: const Duration(milliseconds: 10),
          idleTimeout: const Duration(milliseconds: 45),
        );
        addTearDown(service.dispose);

        await service.setMediaSource(r'C:\videos\ep01.mkv');
        final first = await service.requestThumbnail(
          const Duration(seconds: 2),
        );
        expect(first, isNotNull);
        expect(decoder.openedLocators, <String>[r'C:\videos\ep01.mkv']);
        expect(decoder.closeCount, 0);

        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(decoder.closeCount, 1);

        // Next uncached bucket lazily re-opens the decoder.
        final second = await service.requestThumbnail(
          const Duration(seconds: 10),
        );
        expect(second, isNotNull);
        expect(decoder.openedLocators, <String>[
          r'C:\videos\ep01.mkv',
          r'C:\videos\ep01.mkv',
        ]);
      },
    );

    test('dispose is idempotent and isolates subsequent calls', () async {
      final decoder = _FakeThumbnailFrameDecoder()
        ..throwOnDispose = true
        ..throwOnClose = true;
      final service = DefaultThumbnailPreviewService(
        decoder: decoder,
        width: 8,
        height: 8,
        debounceDuration: const Duration(milliseconds: 20),
      );

      await service.setMediaSource(r'C:\videos\ep01.mkv');
      final pending = service.requestThumbnail(const Duration(seconds: 4));

      await service.dispose();
      await service.dispose();

      expect(await pending, isNull);
      expect(decoder.disposeCount, 1);
      await service.setMediaSource(r'C:\videos\ep02.mkv');
      expect(
        await service.requestThumbnail(const Duration(seconds: 8)),
        isNull,
      );
      service.cancelPending();
    });

    test(
      'retries open automatically after initial open failure and backs off repeated failures',
      () async {
        final decoder = _FakeThumbnailFrameDecoder()..failOpenCount = 1;
        final service = DefaultThumbnailPreviewService(
          decoder: decoder,
          width: 8,
          height: 8,
          debounceDuration: const Duration(milliseconds: 10),
          bucketSeconds: 2,
          openRetryBackoff: const Duration(milliseconds: 80),
        );
        addTearDown(service.dispose);

        await service.setMediaSource(r'C:\videos\ep01.mkv');
        expect(
          await service.requestThumbnail(const Duration(seconds: 2)),
          isNull,
        );
        expect(decoder.openedLocators, hasLength(1));

        // Second request must re-attempt open instead of staying poisoned.
        final recovered = await service.requestThumbnail(
          const Duration(seconds: 4),
        );
        expect(recovered, isNotNull);
        expect(recovered!.bucketSeconds, 4);
        expect(decoder.openedLocators, hasLength(2));

        // Two consecutive open failures engage backoff to prevent storms,
        // then allow retry once the backoff window elapses.
        decoder.returnFalseOnOpen = true;
        await service.setMediaSource(r'C:\videos\ep02.mkv');
        expect(
          await service.requestScrubThumbnail(const Duration(seconds: 2)),
          isNull,
        );
        expect(
          await service.requestScrubThumbnail(const Duration(seconds: 4)),
          isNull,
        );
        final opensBeforeBackoff = decoder.openedLocators.length;
        expect(
          await service.requestScrubThumbnail(const Duration(seconds: 6)),
          isNull,
        );
        expect(decoder.openedLocators.length, opensBeforeBackoff);

        decoder.returnFalseOnOpen = false;
        await Future<void>.delayed(const Duration(milliseconds: 95));
        final afterBackoff = await service.requestScrubThumbnail(
          const Duration(seconds: 6),
        );
        expect(afterBackoff, isNotNull);
        expect(decoder.openedLocators.length, opensBeforeBackoff + 1);
      },
    );

    test(
      'same-bucket hover micro-jitter does not cancel in-flight decode',
      () async {
        final decoder = _FakeThumbnailFrameDecoder();
        final gate = Completer<void>();
        decoder.onDecodeHook = (_) => gate.future;

        final service = DefaultThumbnailPreviewService(
          decoder: decoder,
          width: 8,
          height: 8,
          debounceDuration: const Duration(milliseconds: 15),
          bucketSeconds: 2,
        );
        addTearDown(service.dispose);

        await service.setMediaSource(r'C:\videos\ep01.mkv');

        final f1 = service.requestThumbnail(
          const Duration(seconds: 10, milliseconds: 100),
        );
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(decoder.decodedPositions, <Duration>[
          const Duration(seconds: 10),
        ]);

        // Pointer jitters within the same 2s bucket [10s..12s) while decoding.
        final f2 = service.requestThumbnail(
          const Duration(seconds: 11, milliseconds: 700),
        );
        // Duration metadata updating on the same file with same bucket also preserves decode.
        await service.setMediaSource(
          r'C:\videos\ep01.mkv',
          duration: const Duration(minutes: 24),
        );

        gate.complete();
        final r1 = await f1;
        final r2 = await f2;
        expect(r1, isNotNull);
        expect(r2, isNotNull);
        expect(r1!.bucketSeconds, 10);
        expect(r2!.bucketSeconds, 10);
        expect(decoder.decodedPositions, <Duration>[
          const Duration(seconds: 10),
        ]);
      },
    );

    test(
      'self-heals when worker exits mid-session and re-opens cleanly',
      () async {
        final decoder = _FakeThumbnailFrameDecoder()
          ..simulateWorkerExitOnDecode = true;
        final service = DefaultThumbnailPreviewService(
          decoder: decoder,
          width: 8,
          height: 8,
          debounceDuration: const Duration(milliseconds: 10),
          bucketSeconds: 2,
        );
        addTearDown(service.dispose);

        await service.setMediaSource(r'C:\videos\ep01.mkv');
        final res = await service.requestThumbnail(const Duration(seconds: 8));
        expect(res, isNotNull);
        expect(res!.bucketSeconds, 8);
        expect(decoder.openedLocators, <String>[
          r'C:\videos\ep01.mkv',
          r'C:\videos\ep01.mkv',
        ]);
        expect(decoder.decodedPositions, <Duration>[
          const Duration(seconds: 8),
          const Duration(seconds: 8),
        ]);
      },
    );
  });

  group('LibmpvThumbnailFrameDecoder', () {
    test('fails open cleanly when libmpvPath is missing or invalid', () async {
      final decoder = LibmpvThumbnailFrameDecoder(
        libmpvPath: r'C:\nonexistent\path\libmpv-2.dll',
      );
      await decoder.open(r'C:\nonexistent\video.mkv');
      expect(
        await decoder.decodeFrameAt(
          const Duration(seconds: 5),
          width: 168,
          height: 94,
        ),
        isNull,
      );
      await decoder.close();
      await decoder.dispose();
      await decoder.dispose();
    });
  });
}
