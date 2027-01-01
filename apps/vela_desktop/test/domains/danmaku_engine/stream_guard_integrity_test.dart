import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:vela_desktop/src/danmaku/danmu_stream_guard.dart';

void main() {
  for (final declared in [2, 3, 4]) {
    test('declared $declared vs three decoded bytes', () async {
      final abort = Completer<void>();
      final body = Stream<List<int>>.fromIterable([
        [1],
        [2, 3],
      ]);
      final read = DanmuStreamGuard.read(
        Future.value(http.StreamedResponse(body, 200, contentLength: declared)),
        abort: abort,
        timeout: const Duration(seconds: 1),
      );
      if (declared == 3) {
        expect((await read).bodyBytes, [1, 2, 3]);
        expect(abort.isCompleted, isFalse);
      } else {
        await expectLater(
          read,
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'reason',
              'length_mismatch',
            ),
          ),
        );
        expect(abort.isCompleted, isTrue);
      }
    });
  }

  test(
    'declared overflow cancels before first byte and ignores stalled cleanup',
    () async {
      final abort = Completer<void>();
      final cleanup = Completer<void>();
      addTearDown(cleanup.complete);
      var cancelled = false;
      final body = StreamController<List<int>>(
        onCancel: () {
          cancelled = true;
          return cleanup.future;
        },
      );
      final read = DanmuStreamGuard.read(
        Future.value(
          http.StreamedResponse(
            body.stream,
            200,
            contentLength: DanmuStreamGuard.maxBytes + 1,
          ),
        ),
        abort: abort,
        timeout: const Duration(seconds: 1),
      );
      await expectLater(
        read,
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'reason',
            'byte_limit',
          ),
        ),
      );
      expect(abort.isCompleted, isTrue);
      expect(cancelled, isTrue);
    },
  );

  test(
    'an error body over the cap preserves status and Retry-After only',
    () async {
      final abort = Completer<void>();
      final read = DanmuStreamGuard.read(
        Future.value(
          http.StreamedResponse(
            Stream.value(List.filled(DanmuStreamGuard.maxErrorBytes + 1, 1)),
            429,
            headers: {'Retry-After': '60'},
          ),
        ),
        abort: abort,
        timeout: const Duration(seconds: 1),
      );
      final response = await read;
      expect(response.statusCode, 429);
      expect(response.headers['retry-after'], '60');
      expect(response.bodyBytes, isEmpty);
      expect(abort.isCompleted, isTrue);
    },
  );
}
