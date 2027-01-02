import 'package:vela_core/vela_core.dart';

import '../auth/playback_auth_session.dart';
import '../common/remote_scan_batch_builder.dart';

/// Conservative limit for automatic WebDAV scans without explicit user consent.
const int kWebdavAutoConfirmMissingLimit = 4;

/// Hard upper bound for a single user-initiated missing-item confirmation run.
const int kWebdavMaxMissingConfirmItems = 64;

/// Maximum HEAD probes executed per batch during missing-item confirmation.
const int kWebdavMissingConfirmBatchSize = 4;

/// Verifies a single missing candidate with `HEAD` (redirects disabled).
typedef WebdavHeadConfirmFn = Future<void> Function(
  SourceItemRef item,
  RemoteScanBatchBuilder confirmation,
);

/// Outcome of running bounded missing-item confirmation.
final class WebdavMissingConfirmOutcome {
  const WebdavMissingConfirmOutcome({
    required this.exceededLimit,
    required this.aborted,
    required this.confirmedIds,
  });

  final bool exceededLimit;
  final bool aborted;
  final Set<String> confirmedIds;
}

/// Confirms unseen WebDAV items in bounded batches (`<= 4` items per batch).
///
/// - Automatic scans keep [maxConfirmMissing] at
///   [kWebdavAutoConfirmMissingLimit] (`4`), sending `0` HEAD requests when
///   more than 4 items are unseen and recording `pendingMissingCount`.
/// - User-initiated confirmation passes up to
///   [kWebdavMaxMissingConfirmItems] (`64`, at most 16 batches of 4).
/// - All-or-nothing: any 200, 403, 401, 302, malformed/empty response,
///   network error, timeout, or cancellation aborts immediately and discards
///   every 404 observed so far.
Future<WebdavMissingConfirmOutcome> confirmWebdavMissing({
  required RemoteScanBatchBuilder scan,
  required List<SourceItemRef> prior,
  required WebdavHeadConfirmFn headCheck,
  int maxConfirmMissing = kWebdavAutoConfirmMissingLimit,
  void Function(int checked, int total)? onProgress,
}) async {
  final effectiveLimit = maxConfirmMissing < 0
      ? 0
      : maxConfirmMissing.clamp(0, kWebdavMaxMissingConfirmItems);

  if (prior.length > effectiveLimit) {
    scan.incomplete();
    if (effectiveLimit <= kWebdavAutoConfirmMissingLimit) {
      scan.markPendingMissing(prior.length);
    }
    return const WebdavMissingConfirmOutcome(
      exceededLimit: true,
      aborted: true,
      confirmedIds: {},
    );
  }

  if (prior.isEmpty) {
    return const WebdavMissingConfirmOutcome(
      exceededLimit: false,
      aborted: false,
      confirmedIds: {},
    );
  }

  final confirmed = <String>{};
  final total = prior.length;
  var checked = 0;

  for (
    var start = 0;
    start < total;
    start += kWebdavMissingConfirmBatchSize
  ) {
    final end = (start + kWebdavMissingConfirmBatchSize).clamp(0, total);
    for (var i = start; i < end; i++) {
      final item = prior[i];
      scan.checkActive?.call();
      try {
        await headCheck(item, scan);
        // Unexpected 200 means the resource still exists or was omitted.
        scan.incomplete();
        return const WebdavMissingConfirmOutcome(
          exceededLimit: false,
          aborted: true,
          confirmedIds: {},
        );
      } on FormatException {
        scan.incomplete();
        return const WebdavMissingConfirmOutcome(
          exceededLimit: false,
          aborted: true,
          confirmedIds: {},
        );
      } on PlaybackConnectionFailure catch (error) {
        if (error.report.status != ConnectionStatus.notFound) {
          scan.incomplete(error.report.status);
          return const WebdavMissingConfirmOutcome(
            exceededLimit: false,
            aborted: true,
            confirmedIds: {},
          );
        }
      }
      scan.checkActive?.call();
      confirmed.add(item.providerItemId);
      checked++;
      onProgress?.call(checked, total);
    }
  }

  scan.recordConfirmedMissing(confirmed);
  return WebdavMissingConfirmOutcome(
    exceededLimit: false,
    aborted: false,
    confirmedIds: Set<String>.unmodifiable(confirmed),
  );
}
