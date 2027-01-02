import 'package:flutter/foundation.dart' show mapEquals;
import 'package:vela_core/vela_core.dart';

import '../stream_play/index.dart'
    show
        MediaServerAdapterBase,
        PlaybackConnectionFailure,
        WebdavMediaSourceAdapter;
import '../workspace_library_coordinator.dart' show WorkspaceScanSummary;

/// In-memory store binding pending WebDAV missing-item confirmation counts
/// to exact endpoint configurations, adapter instances, and scan generations.
final class WorkspacePendingMissingStore {
  final _records = <String, ({int count, Map<String, Object?> json, RemoteMediaSourceAdapter adapter})>{};

  int count(String endpointId, {required bool disposed,
    required RemoteMediaSourceAdapter? adapter, required MediaSourceEndpoint? endpoint,
  }) {
    final rec = _records[endpointId];
    if (rec == null) return 0;
    if (disposed || !identical(rec.adapter, adapter) || endpoint == null ||
        !endpoint.enabled || !mapEquals(endpoint.toJson(), rec.json)) {
      _records.remove(endpointId);
      return 0;
    }
    return rec.count;
  }

  bool takeAndMatches(String endpointId, {
    required RemoteMediaSourceAdapter adapter, required MediaSourceEndpoint endpoint,
  }) {
    final rec = _records.remove(endpointId);
    return rec == null ||
        (identical(rec.adapter, adapter) && mapEquals(endpoint.toJson(), rec.json));
  }

  void record(String endpointId, {required int count,
    required RemoteMediaSourceAdapter adapter, required MediaSourceEndpoint endpoint,
  }) => _records[endpointId] = (count: count, json: endpoint.toJson(), adapter: adapter);

  void remove(String endpointId) => _records.remove(endpointId);
  void clear() => _records.clear();
}

Future<List<SourceItemRef>> _loadLiveUnseen(
  LibraryCatalogSnapshot view,
  String endpointId,
  Set<String> seenIds,
) async {
  final prior = (await view.sourceItems()).where(
    (s) => s.endpointId == endpointId && !seenIds.contains(s.providerItemId),
  );
  final facts = await view.factsForKeys(prior.map((s) => s.key));
  return prior
      .where(
        (s) => facts[s.key]?.availability != SourceItemAvailability.missing,
      )
      .toList(growable: false);
}

/// Executes a remote endpoint scan, persists discovered batches inside one
/// catalog transaction, and returns a summary without falsely reporting full
/// success on partial results.
///
/// When [confirmMissing] is true on a WebDAV endpoint, runs a fresh full
/// `PROPFIND` traversal followed by bounded batch `HEAD` confirmation (up to
/// [WebdavMediaSourceAdapter.maxMissingConfirmItems]) and re-checks inside the
/// final SQLite transaction that every live unseen item was confirmed 404.
Future<WorkspaceScanSummary> runWorkspaceRemoteScan({
  required LibraryCatalogRepository repo,
  required MediaSourceEndpoint endpoint,
  required RemoteMediaSourceAdapter? adapter,
  required String sessionId,
  required void Function() checkRemote,
  required void Function() invalidateScan,
  required void Function(List<String> affectedSeriesIds) onCatalogChanged,
  bool confirmMissing = false,
  void Function(int checked, int total, int remaining)? onMissingProgress,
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
    var unseenCount = 0;
    final scan = switch (adapter) {
      WebdavMediaSourceAdapter() => await adapter.scanToBatches(
        scanSessionId: sessionId,
        checkActive: checkRemote,
        maxConfirmMissing: confirmMissing
            ? WebdavMediaSourceAdapter.maxMissingConfirmItems
            : WebdavMediaSourceAdapter.autoConfirmMissingLimit,
        onMissingConfirmProgress: confirmMissing && onMissingProgress != null
            ? (checked, total) => onMissingProgress(
                checked,
                total,
                (total - checked).clamp(0, total),
              )
            : null,
        unseen: (seen) => repo.readCatalogSnapshot((view) async {
          final items = await _loadLiveUnseen(view, endpointId, seen);
          unseenCount = items.length;
          return items;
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
    final seenIds = {
      for (final batch in scan.batches)
        for (final item in batch.items) item.item.providerItemId,
    };
    final complete = scan.completion.mayMarkMissing;
    var finished = complete;
    var unconfirmedInTx = false;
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
        if (complete && adapter is WebdavMediaSourceAdapter) {
          final liveUnseen = await _loadLiveUnseen(tx, endpointId, seenIds);
          final liveIds = liveUnseen.map((s) => s.providerItemId).toSet();
          if (liveIds.difference(scan.confirmedMissingIds).isNotEmpty) {
            finished = false;
            unconfirmedInTx = true;
          }
        }
        // finishScan also advances last_scanned_at, even for partial input.
        if (finished) await tx.finishScan(scan.completion);
        checkRemote();
      });
      onCatalogChanged(affected.toList(growable: false));
    }

    final capExceeded =
        confirmMissing &&
        !finished &&
        unseenCount > WebdavMediaSourceAdapter.maxMissingConfirmItems;
    final pendingCount =
        !confirmMissing && !finished && scan.pendingMissingCount > 0
            ? scan.pendingMissingCount
            : 0;

    final String message;
    if (finished) {
      message = confirmMissing ? '已完成缺失核对' : '扫描完成';
    } else if (unconfirmedInTx) {
      message = '核对缺失中止：检测到未核验的旧记录，已保留原有记录，请重试';
    } else if (capExceeded) {
      message =
          '未见记录超过 ${WebdavMediaSourceAdapter.maxMissingConfirmItems} 项，已保留原有记录，请检查片源目录';
    } else if (pendingCount > 0) {
      message = '检测到 $pendingCount 项待核对缺失，已保留原有记录，请点击「分批核对缺失」';
    } else if (confirmMissing) {
      message = switch (scan.status) {
        ConnectionStatus.forbidden => '核对缺失中止：部分目录或文件无法访问，已保留原记录',
        ConnectionStatus.authFailed => '核对缺失中止：认证失败，已保留原记录',
        _ => '核对缺失中止（${scan.status.safeMessage}），已保留原记录，可重试扫描',
      };
    } else if (adapter is WebdavMediaSourceAdapter &&
        scan.status == ConnectionStatus.forbidden) {
      message = '部分目录无法访问，已保留原记录，请重试扫描';
    } else {
      message = '${scan.status.safeMessage}，已保留原有片源，请重试扫描';
    }

    return WorkspaceScanSummary(
      endpointId: endpointId,
      succeeded: finished,
      itemCount: scan.itemCount,
      pendingMissingCount: pendingCount,
      connectionStatus: unconfirmedInTx
          ? ConnectionStatus.protocolError
          : scan.status,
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
