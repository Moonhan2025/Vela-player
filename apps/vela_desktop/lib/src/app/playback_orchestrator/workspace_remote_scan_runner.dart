import 'package:flutter/foundation.dart' show mapEquals;
import 'package:vela_core/vela_core.dart';

import '../stream_play/index.dart'
    show
        MediaServerAdapterBase,
        PlaybackConnectionFailure,
        WebdavMediaSourceAdapter;
import '../workspace_library_coordinator.dart' show WorkspaceScanSummary;

/// Executes a remote endpoint scan, persists discovered batches inside one
/// catalog transaction, and returns a summary without falsely reporting full
/// success on partial results.
Future<WorkspaceScanSummary> runWorkspaceRemoteScan({
  required LibraryCatalogRepository repo,
  required MediaSourceEndpoint endpoint,
  required RemoteMediaSourceAdapter? adapter,
  required String sessionId,
  required void Function() checkRemote,
  required void Function() invalidateScan,
  required void Function(List<String> affectedSeriesIds) onCatalogChanged,
}) async {
  final endpointId = endpoint.endpointId;
  WorkspaceScanSummary failure(String message, [ConnectionStatus? status]) =>
      WorkspaceScanSummary(
        endpointId: endpointId,
        succeeded: false,
        message: message,
        connectionStatus: status,
      );

  try {
    final scan = switch (adapter) {
      WebdavMediaSourceAdapter() => await adapter.scanToBatches(
        scanSessionId: sessionId,
        checkActive: checkRemote,
        unseen: (seen) => repo.readCatalogSnapshot((view) async {
          final prior = (await view.sourceItems()).where(
            (s) =>
                s.endpointId == endpointId &&
                !seen.contains(s.providerItemId),
          );
          final facts = await view.factsForKeys(prior.map((s) => s.key));
          return prior
              .where(
                (s) =>
                    facts[s.key]?.availability !=
                    SourceItemAvailability.missing,
              )
              .toList();
        }),
      ),
      MediaServerAdapterBase() => await adapter.scanToBatches(
        scanSessionId: sessionId,
        checkActive: checkRemote,
      ),
      _ => throw PlaybackConnectionFailure(
        ConnectionReport(status: ConnectionStatus.unsupported),
      ),
    };

    checkRemote();
    final complete = scan.completion.mayMarkMissing;
    final affected = <String>{};
    if (complete || scan.batches.isNotEmpty || scan.series.isNotEmpty) {
      await repo.catalogTransaction((tx) async {
        checkRemote();
        final current = (await tx.endpoints())
            .where((ep) => ep.endpointId == endpointId)
            .firstOrNull;
        if (current == null || !mapEquals(current.toJson(), endpoint.toJson())) {
          invalidateScan();
        }
        checkRemote();
        final existing = (await tx.series()).map((s) => s.canonicalId).toSet();
        checkRemote();
        for (final record in scan.series) {
          if (existing.add(record.canonicalId)) {
            await tx.putSeries(record);
            checkRemote();
            affected.add(record.canonicalId);
          }
        }
        for (var batch in scan.batches) {
          if (adapter is MediaServerAdapterBase) {
            final unknown = batch.items.where((i) => i.facts.directPlay == null);
            if (unknown.isNotEmpty) {
              final known = await tx.factsForKeys(
                unknown.map((i) => i.item.key),
              );
              checkRemote();
              batch = scan.withPriorPlayHints(batch, known);
            }
          }
          await tx.applyScanBatch(batch);
          checkRemote();
          for (final item in batch.items) {
            final sid = item.item.seriesCanonicalId;
            if (sid != null) affected.add(sid);
          }
        }
        // finishScan also advances last_scanned_at, even for partial input.
        if (complete) await tx.finishScan(scan.completion);
        checkRemote();
      });
      onCatalogChanged(affected.toList(growable: false));
    }
    final message = complete
        ? '扫描完成'
        : adapter is WebdavMediaSourceAdapter &&
                scan.status == ConnectionStatus.forbidden
            ? '部分目录无法访问，已保留原记录，请重试扫描'
            : '${scan.status.safeMessage}，已保留原有片源，请重试扫描';
    return WorkspaceScanSummary(
      endpointId: endpointId,
      succeeded: complete,
      itemCount: scan.itemCount,
      connectionStatus: scan.status,
      message: message,
    );
  } on PlaybackConnectionFailure catch (error) {
    checkRemote();
    return failure('${error.report.safeMessage}，请重试扫描', error.report.status);
  } catch (_) {
    checkRemote();
    return failure(
      ConnectionStatus.unknown.safeMessage,
      ConnectionStatus.unknown,
    );
  }
}
