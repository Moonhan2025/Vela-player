import 'dart:async';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// One absolute deadline covers headers and the complete decoded byte stream.
/// The transport retains ownership of HTTP status handling and of its pool.
abstract final class DanmuStreamGuard {
  // Match the existing offline archive's decoded-body budget. At 50k rows
  // this allows ~670 bytes per row, including UTF-8 text and provider fields.
  static const maxBytes = 32 * 1024 * 1024;
  static const maxErrorBytes = 64 * 1024;

  static Future<http.Response> read(
    Future<http.StreamedResponse> headers, {
    required Completer<void> abort,
    required Duration? timeout,
    Future<void>? cancelled,
    ({String mime, void Function(List<int>) add, Uint8List Function() finish})?
    frames,
  }) {
    final result = Completer<http.Response>();
    final clock = Stopwatch()..start();
    Timer? deadline;
    StreamSubscription<List<int>>? subscription;
    http.StreamedResponse? response;
    late Map<String, String> fields;

    void finish({Object? error, Uint8List? bytes}) {
      if (result.isCompleted) return;
      deadline?.cancel();
      final head = response;
      if (error != null) {
        if (!abort.isCompleted) abort.complete();
        // Never let a stalled upstream's asynchronous cleanup extend the budget.
        subscription?.cancel().ignore();
        // A rejected error body cannot erase an HTTP status or Retry-After.
        if (head == null ||
            head.statusCode == 200 ||
            error is http.RequestAbortedException) {
          result.completeError(error);
          return;
        }
      }
      result.complete(
        http.Response.bytes(
          bytes ?? const [],
          head!.statusCode,
          headers: fields,
        ),
      );
    }

    void expired() =>
        finish(error: TimeoutException('Sidecar request timed out', timeout));
    if (timeout != null) deadline = Timer(timeout, expired);
    cancelled?.then((_) => finish(error: http.RequestAbortedException()));

    headers
        .then((head) {
          if (result.isCompleted) {
            head.stream.listen(null, onError: (Object _) {}).cancel().ignore();
            return;
          }
          response = head;
          fields = head.headers.map((k, v) => MapEntry(k.toLowerCase(), v));
          final limit = head.statusCode == 200 ? maxBytes : maxErrorBytes;
          // IOClient transparently decompresses gzip but keeps its wire length.
          final coding = fields['content-encoding']?.trim().toLowerCase();
          final declared =
              coding == null || coding.isEmpty || coding == 'identity'
              ? head.contentLength
              : null;
          final mime = fields['content-type']
              ?.split(';')
              .first
              .trim()
              .toLowerCase();
          final sink = head.statusCode == 200 && mime == frames?.mime
              ? frames
              : null;
          final bytes = BytesBuilder(copy: false);
          var received = 0;
          void reject(String code) => finish(error: FormatException(code));
          void accept(List<int> chunk) {
            if (result.isCompleted) return;
            if (timeout != null && clock.elapsed >= timeout) return expired();
            final size = received + chunk.length;
            if (size > limit) return reject('byte_limit');
            if (declared != null && size > declared) {
              return reject('length_mismatch');
            }
            received = size;
            try {
              if (sink == null) {
                bytes.add(chunk);
              } else {
                sink.add(chunk);
              }
            } catch (error) {
              finish(error: error);
            }
          }

          void done() {
            if (result.isCompleted) return;
            if (timeout != null && clock.elapsed >= timeout) return expired();
            if (declared != null && received != declared) {
              return reject('length_mismatch');
            }
            try {
              finish(bytes: sink?.finish() ?? bytes.takeBytes());
            } catch (error) {
              finish(error: error);
            }
          }

          subscription = head.stream.listen(
            accept,
            onError: (Object error) => finish(error: error),
            onDone: done,
          );
          if (declared != null && declared > limit) reject('byte_limit');
        })
        .catchError((Object error) => finish(error: error));
    return result.future;
  }
}
