// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../../../app/playback_orchestrator/index.dart';
import '../../vela_toast.dart';
import '../../workspace/workspace.dart';
import 'catalog_projection.dart';
import 'media_jobs_and_backfill.dart';

/// Manages endpoint scanning, cancellation, and user-initiated bounded WebDAV
/// missing-item confirmation progress state.
final class WorkspaceEndpointScanActions {
  WorkspaceEndpointScanActions({
    required this.controller,
    required this.isDisposed,
    required this.onScanChange,
    required this.refresh,
    required this.publish,
    required this.cards,
    required this.jobs,
  });

  final VelaPlayerController Function() controller;
  final bool Function() isDisposed;
  final VoidCallback onScanChange, publish;
  final Future<void> Function() refresh;
  final WorkspaceCatalogProjection cards;
  final WorkspaceMediaJobs jobs;

  final Map<String, WorkspaceSourceScanProgress> _scanProgressByEndpoint = {};

  bool get isScanning => _scanProgressByEndpoint.isNotEmpty;
  WorkspaceSourceScanProgress? progressFor(String endpointId) =>
      _scanProgressByEndpoint[endpointId];
  void clearProgress(String endpointId) =>
      _scanProgressByEndpoint.remove(endpointId);

  Future<void> scanEndpoint(String endpointId) async {
    if (isDisposed() || _scanProgressByEndpoint.containsKey(endpointId)) return;
    _scanProgressByEndpoint[endpointId] = const WorkspaceSourceScanProgress(
      statusLabel: '正在扫描片源…',
    );
    publish();
    onScanChange();
    try {
      final summary = await controller().workspaceLibrary.scanEndpoint(
        endpointId,
      );
      if (!isDisposed() &&
          summary.succeeded &&
          (summary.relinked > 0 || summary.review > 0)) {
        controller().pushToast(
          '扫描完成，已恢复 ${summary.relinked} 个文件的关联',
          subtitle: summary.review > 0
              ? '${summary.review} 个文件需核对剧集和时间轴，请在选集中确认版本'
              : null,
        );
      }
      if (!isDisposed() && !summary.succeeded && summary.message != null) {
        controller().pushToast(
          summary.cancelled
              ? '已取消扫描'
              : (summary.pendingMissingCount > 0 ? '需核对缺失项' : '扫描失败'),
          subtitle: summary.cancelled && summary.message == '已取消扫描'
              ? null
              : summary.message,
          kind: summary.cancelled ? VelaToastKind.info : VelaToastKind.warning,
        );
      }
    } finally {
      await _finish(endpointId);
    }
  }

  Future<void> confirmMissingForEndpoint(String endpointId) async {
    if (isDisposed() || _scanProgressByEndpoint.containsKey(endpointId)) return;
    final hint = controller().workspaceLibrary.pendingMissingCount(endpointId);
    _scanProgressByEndpoint[endpointId] = WorkspaceSourceScanProgress(
      statusLabel: '正在核对缺失项…',
      processedCount: 0,
      totalCount: hint > 0 ? hint : null,
      fraction: hint > 0 ? 0.0 : null,
    );
    publish();
    onScanChange();
    try {
      final summary = await controller()
          .workspaceLibrary
          .confirmMissingForEndpoint(
            endpointId,
            onProgress: (checked, total, remaining) {
              if (isDisposed() ||
                  _scanProgressByEndpoint[endpointId]?.cancelling != false) {
                return;
              }
              _scanProgressByEndpoint[endpointId] = WorkspaceSourceScanProgress(
                statusLabel: '正在核对缺失项（剩余 $remaining 项）…',
                processedCount: checked,
                totalCount: total,
                fraction: total > 0 ? checked / total : null,
              );
              onScanChange();
            },
          );
      if (!isDisposed() && (summary.succeeded || summary.message != null)) {
        controller().pushToast(
          summary.succeeded
              ? (summary.message ?? '已完成缺失核对')
              : (summary.cancelled ? '已取消核对' : '核对未完成'),
          subtitle:
              summary.succeeded ||
                  (summary.cancelled && summary.message == '已取消核对')
              ? null
              : summary.message,
          kind: summary.succeeded
              ? VelaToastKind.success
              : (summary.cancelled ? VelaToastKind.info : VelaToastKind.warning),
        );
      }
    } finally {
      await _finish(endpointId);
    }
  }

  Future<void> _finish(String endpointId) async {
    _scanProgressByEndpoint.remove(endpointId);
    if (!isDisposed()) {
      jobs.syncMatchGeneration();
      publish();
      onScanChange();
      await refresh();
    }
  }

  Future<void> cancelEndpointScan(String endpointId) async {
    if (isDisposed() ||
        _scanProgressByEndpoint[endpointId]?.cancelling != false) {
      return;
    }
    _scanProgressByEndpoint[endpointId] = const WorkspaceSourceScanProgress(
      statusLabel: '正在取消扫描…',
      cancelling: true,
    );
    onScanChange();
    await controller().workspaceLibrary.cancelEndpointScan(endpointId);
  }

  Future<void> scanAllEndpoints() async {
    if (isDisposed()) return;
    final enabledIds = cards.endpoints
        .where((ep) => ep.enabled)
        .map((ep) => ep.endpointId)
        .toList(growable: false);
    for (final id in enabledIds) {
      if (isDisposed()) break;
      await scanEndpoint(id);
    }
  }
}
