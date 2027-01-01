import 'dart:async';

import 'package:vela_core/vela_core.dart';

final class PlaybackReportFlushSummary {
  PlaybackReportFlushSummary({
    required this.attempted,
    required this.acknowledged,
    required this.failed,
    required this.skipped,
    Map<String, ConnectionReport> failures = const {},
  }) : failures = Map.unmodifiable(failures);

  final int attempted;
  final int acknowledged;
  final int failed;
  final int skipped;
  final Map<String, ConnectionReport> failures;
}

/// Serially drains [PendingPlaybackReport] entries from [LibraryCatalogRepository],
/// acknowledging only on confirmed server delivery and preserving newer revisions
/// via SQLite's `ackPendingPlaybackReport(reportKey, report.revision)` guard.
///
/// Network/500/timeout errors leave the pending item durable in the outbox and
/// never throw uncaught exceptions.
final class PlaybackReportFlushService {
  PlaybackReportFlushService({
    required this._repository,
    required this._reporterForEndpoint,
  });

  final LibraryCatalogRepository _repository;
  final PlaybackReporter? Function(String endpointId) _reporterForEndpoint;
  Future<void> _tail = Future<void>.value();

  Future<PlaybackReportFlushSummary> flushPending({String? endpointId}) {
    final next = _tail.then((_) => _runFlush(endpointId: endpointId));
    _tail = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  Future<PlaybackReportFlushSummary> _runFlush({String? endpointId}) async {
    final List<PendingPlaybackReport> pending;
    try {
      pending = await _repository.readCatalogSnapshot(
        (view) => view.pendingPlaybackReports(endpointId: endpointId),
      );
    } catch (_) {
      return PlaybackReportFlushSummary(
        attempted: 0,
        acknowledged: 0,
        failed: 0,
        skipped: 0,
      );
    }

    var attempted = 0;
    var acknowledged = 0;
    var failed = 0;
    var skipped = 0;
    final failures = <String, ConnectionReport>{};

    for (final report in pending) {
      final reporter = _reporterForEndpoint(report.endpointId);
      if (reporter == null) {
        skipped++;
        continue;
      }
      attempted++;
      ConnectionReport delivery;
      try {
        delivery = await reporter.reportPlayback(report);
      } catch (_) {
        delivery = ConnectionReport(status: ConnectionStatus.unknown);
      }

      if (delivery.ok) {
        try {
          await _repository.catalogTransaction(
            (tx) => tx.ackPendingPlaybackReport(
              report.reportKey,
              report.revision,
            ),
          );
          acknowledged++;
        } catch (_) {
          failed++;
          failures[report.reportKey] = ConnectionReport(
            status: ConnectionStatus.unknown,
          );
        }
      } else {
        failed++;
        failures[report.reportKey] = delivery;
      }
    }

    return PlaybackReportFlushSummary(
      attempted: attempted,
      acknowledged: acknowledged,
      failed: failed,
      skipped: skipped,
      failures: failures,
    );
  }
}
