import 'package:file_selector/file_selector.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../../app/playback_orchestrator/index.dart';
import '../../appearance_tokens_ext.dart';
import '../../control_center/control_center_widgets.dart';
import '../../vela_toast.dart';
import '../../workspace/workspace.dart';
import 'bangumi_search_dialog.dart';
import 'catalog_projection.dart';
import 'hero_and_drawer_projection.dart';
import 'workspace_history_and_labels.dart';
import 'media_jobs_and_backfill.dart';
import 'workspace_preferences_and_nav.dart';

final class WorkspaceActions {
  WorkspaceActions({
    required this.controller, required this.isDisposed, required this.onChanged,
    required this.refresh, required this.publish, required this.cards,
    required this.nav, required this.jobs, required this.presentation, this.localDirectoryPicker,
  });

  final VelaPlayerController Function() controller;
  final bool Function() isDisposed;
  final VoidCallback onChanged, publish;
  final Future<void> Function() refresh;
  final WorkspaceCatalogProjection cards;
  final WorkspaceNavigation nav;
  final WorkspaceMediaJobs jobs;
  final WorkspacePresentation presentation;
  final Future<String?> Function()? localDirectoryPicker;

  List<WorkspaceSourceEndpointModel> _endpointModels = const [];
  final Map<String, WorkspaceSourceScanProgress> _scanProgressByEndpoint = {};
  final Map<String, ConnectionReport> _connectionReportsByEndpoint = {};

  bool get isScanning => _scanProgressByEndpoint.isNotEmpty;
  List<WorkspaceSourceEndpointModel> get endpointModels => _endpointModels;

  Future<void> playSeries(
    String seriesCanonicalId, {
    bool? isMovie,
  }) async {
    if (isDisposed()) return;
    final result = await controller().openSeriesAction(
      seriesCanonicalId,
      isMovie: isMovie,
    );
    if (isDisposed()) return;
    switch (result.outcome) {
      case MultiSourcePlaybackOutcome.playing:
        nav.closeDrawer();
      case MultiSourcePlaybackOutcome.openDrawer:
        await nav.openSeriesDrawer(seriesCanonicalId);
      case MultiSourcePlaybackOutcome.unavailable:
      case MultiSourcePlaybackOutcome.failed:
        await refresh();
      case MultiSourcePlaybackOutcome.cancelled:
        break;
    }
  }

  Future<void> retryUnavailableSeries(WorkspaceSeriesCardModel item) async {
    if (isDisposed()) return;
    retryWorkspaceSources(controller());
    await refresh();
    if (isDisposed()) return;
    await playSeries(item.canonicalId, isMovie: item.isMovie);
  }

  Future<void> playDrawerPrimary(WorkspaceDrawerModel model) async {
    if (isDisposed()) return;
    final action = model.primaryAction;
    if (action.hasUnwatchedGap) {
      controller().pushToast('缺少第 ${action.skippedGapFromEpisode} 集，请手动选集');
      return;
    }
    final preferred = _resolvePreferredSourceRef(model.seriesCanonicalId,
        nav.drawerSelectedSourceKey, episodeKey: action.episode?.episodeKey);
    if (action.episode != null && nav.drawerSelectedSourceKey != null && preferred == null) {
      controller().pushToast('该版本已不可用，请重新选择');
      return;
    }
    if (action.kind == SeriesPlaybackActionKind.play && action.episode != null) {
      final ep = action.episode!;
      final res = await controller().openLogicalEpisode(
        LogicalEpisodeKey(model.seriesCanonicalId, ep.episodeKey),
        preferredSource: preferred, lockSource: preferred != null,
      );
      if (res.succeeded) nav.closeDrawer();
      return;
    }
    if (action.kind == SeriesPlaybackActionKind.openDrawer) {
      await playDrawerFromFirst(model);
    } else {
      controller().pushToast('当前剧集暂不可用，请手动选集或检查来源');
    }
  }

  Future<void> playDrawerEpisode(
    WorkspaceDrawerEpisodeModel episode, {
    int? startPositionMs,
    SourceItemKey? version,
  }) async {
    final seriesId = nav.drawerSeriesId;
    if (isDisposed() || seriesId == null) return;
    final preferred = _resolvePreferredSourceRef(
      seriesId, version ?? nav.drawerSelectedSourceKey, episodeKey: episode.episodeKey,
    );
    if ((version != null && preferred?.key != version) ||
        (nav.drawerSelectedSourceKey != null && preferred == null)) {
      controller().pushToast('该版本已不可用，请重新选择');
      return;
    }
    if (version != null && preferred != null &&
        controller().multiSourcePlayback.activeLogicalEpisode ==
            LogicalEpisodeKey(seriesId, episode.episodeKey)) {
      final result = await controller().switchEpisodeSource(preferred);
      if (result.succeeded) nav.closeDrawer();
      return;
    }
    final res = await controller().openLogicalEpisode(
      LogicalEpisodeKey(seriesId, episode.episodeKey),
      startPositionMs: startPositionMs,
      preferredSource: preferred, lockSource: preferred != null,
    );
    if (res.succeeded) nav.closeDrawer();
  }

  Future<void> playDrawerFromFirst(WorkspaceDrawerModel model) async {
    if (isDisposed() || model.episodes.isEmpty) return;
    await playDrawerEpisode(model.episodes.first, startPositionMs: 0);
  }

  Future<void> selectDrawerSource(SourceItemKey sourceKey) async {
    final seriesId = nav.drawerSeriesId;
    if (isDisposed() || seriesId == null) return;
    nav.selectDrawerVersion(sourceKey);
    await presentation.reloadDrawerModel(seriesId);
    final activeEp = controller().multiSourcePlayback.activeLogicalEpisode;
    if (activeEp != null && activeEp.resolvedSeriesId == seriesId) {
      final ref = _resolvePreferredSourceRef(seriesId, sourceKey, episodeKey: activeEp.episodeKey);
      if (ref != null) {
        await controller().switchEpisodeSource(ref);
      }
    }
  }

  Future<void> saveSeriesPreference(SeriesPreference nextPref) async {
    final seriesId = nav.drawerSeriesId;
    if (isDisposed() || seriesId == null) return;
    await controller().saveSeriesPreference(seriesId, nextPref);
    if (!isDisposed() && nav.drawerSeriesId == seriesId) {
      await refresh();
    }
  }

  Future<void> revertDrawerMerge(WorkspaceDrawerModel model) async {
    if (isDisposed()) return;
    final repo = await controller().workspaceLibrary.ensureRepository();
    if (repo == null || isDisposed()) return;
    final targetOverrideId = await lastWorkspaceMerge(repo, model.seriesCanonicalId);
    if (targetOverrideId == null || isDisposed()) return;
    await controller().revertIdentityOverride(targetOverrideId);
    await refresh();
    if (!isDisposed() && nav.isDrawerOpen && nav.drawerSeriesId != null) {
      await presentation.reloadDrawerModel(nav.drawerSeriesId!);
    }
  }

  Future<void> openMergeSeriesDialog(
    BuildContext context,
    WorkspaceDrawerModel model,
  ) async {
    if (isDisposed()) return;
    final candidates = cards.libraryItems.where((item) =>
        item.canonicalId != model.seriesCanonicalId).toList(growable: false);
    if (candidates.isEmpty) {
      controller().pushToast('暂无可合并的目标番剧', kind: VelaToastKind.info);
      return;
    }
    final targetId = await showControlCenterDialog<String>(
      context: context,
      builder: (dialogContext) {
        final tokens = VelaAppearanceScope.of(dialogContext);
        return AlertDialog(
          backgroundColor: tokens.surfaceColor,
          shape: RoundedRectangleBorder(
            borderRadius: VelaVisualTokensFlutterX.dialogRadius,
            side: BorderSide(color: tokens.hairlineBorderColor),
          ),
          title: Text('合并「${model.title}」到…', maxLines: 2, overflow: TextOverflow.ellipsis,
              style: TextStyle(color: tokens.textPrimaryColor,
                  fontSize: VelaTypographyTokens.display, fontWeight: FontWeight.w700)),
          content: SizedBox(
            width: 400,
            height: 280,
            child: ListView.separated(
              itemCount: candidates.length,
              separatorBuilder: (_, _) => const SizedBox(height: 6),
              itemBuilder: (ctx, idx) {
                final item = candidates[idx];
                final season = item.seasonCount == 1 ? item.action.episode?.seasonNumber : null;
                final source = cards.sources(item.canonicalId).firstOrNull;
                final details = <String>{
                  if (season != null && season > 0) '第 $season 季',
                  item.librarySubtitle, ?item.originalResolutionLabel,
                  if (item.originalTitle != item.title) ?item.originalTitle,
                  if (item.discoverySubject case final subject? when subject.id > 0) 'Bangumi #${subject.id}',
                  if (source != null) ?cards.endpoint(source.endpointId)?.displayName,
                  if (source?.kind == MediaSourceKind.localFile && source?.locator != null)
                    MediaTitleSanitizer.stripDirectory(source!.locator!),
                }.join(' · ');
                return ListTile(
                  shape: RoundedRectangleBorder(
                    borderRadius: VelaVisualTokensFlutterX.controlRadius,
                    side: BorderSide(color: tokens.hairlineBorderColor),
                  ),
                  tileColor: tokens.insetSurfaceColor,
                  title: Text(item.title, maxLines: 1, overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: tokens.textPrimaryColor)),
                  subtitle: Tooltip(message: details, child: Text(details, maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: tokens.textSecondaryColor, fontSize: VelaTypographyTokens.caption))),
                  onTap: () => Navigator.of(dialogContext).pop(item.canonicalId),
                );
              },
            ),
          ),
          actions: <Widget>[
            TextButton(style: tokens.workspaceActionStyle,
                onPressed: () => Navigator.of(dialogContext).pop(), child: const Text('取消')),
          ],
        );
      },
    );
    if (!context.mounted || targetId == null || isDisposed()) return;
    await controller().mergeSeries(
      fromId: model.seriesCanonicalId,
      toId: targetId,
    );
    nav.followMerge(targetId);
    await refresh();
    if (!isDisposed() && nav.isDrawerOpen) {
      await presentation.reloadDrawerModel(targetId);
    }
  }

  Future<void> openRebindBangumiDialog(
    BuildContext context,
    WorkspaceDrawerModel model,
  ) async {
    if (isDisposed()) return;
    final candidate = await showWorkspaceBangumiSearchDialog(
      context, controller: controller, initialKeyword: model.title,
    );
    if (!context.mounted || candidate == null || isDisposed()) return;
    await applyManualBangumiCandidate(
      model.seriesCanonicalId,
      candidate,
      currentTitleForDanmakuInvalidation: model.title,
    );
  }

  /// Applies a user-selected Bangumi candidate to [seriesCanonicalId], clears
  /// negative lookup dedup & old poster cache, immediately fetches/caches the
  /// new poster, and refreshes cards & drawer without altering watch progress.
  Future<void> applyManualBangumiCandidate(
    String seriesCanonicalId,
    BangumiSubjectCandidate candidate, {
    String? currentTitleForDanmakuInvalidation,
  }) async {
    if (isDisposed()) return;
    final repo = await controller().workspaceLibrary.ensureRepository();
    if (repo == null || isDisposed()) return;
    final displayTitle = await bindWorkspaceSubject(repo, seriesCanonicalId, candidate);
    if (displayTitle == null) return;
    final oldKey = jobs.takeMissKey(seriesCanonicalId);
    if (oldKey != null) await controller().workspaceLibrary.negativeCache.forget(oldKey);
    jobs.forgetMedia(seriesCanonicalId);
    controller().displayInfoCoordinator.onManualBangumiBindingChanged();

    await invalidateWorkspaceDanmaku(controller(), [
      seriesCanonicalId,
      ?currentTitleForDanmakuInvalidation,
      displayTitle,
    ]);
    if (isDisposed()) return;
    controller().pushToast(
      '已修正番剧匹配',
      subtitle: displayTitle,
      kind: VelaToastKind.success,
    );
    await refresh();
    if (!isDisposed() && nav.isDrawerOpen && nav.drawerSeriesId == seriesCanonicalId) {
      await presentation.reloadDrawerModel(seriesCanonicalId);
    }
  }

  Future<void> refreshDrawerDanmaku(WorkspaceDrawerModel model) async {
    if (isDisposed()) return;
    await invalidateWorkspaceDanmaku(controller(), [model.seriesCanonicalId, model.title]);
    controller().pushToast(
      '已重置自动弹幕匹配',
      subtitle: '下次播放时将重新聚合弹幕',
      kind: VelaToastKind.info,
    );
  }

  Future<String?> pickLocalDirectory() async {
    if (localDirectoryPicker != null) return localDirectoryPicker!();
    return getDirectoryPath();
  }

  Future<void> saveEndpointDraft(WorkspaceSourceDraft draft) async {
    if (isDisposed()) return;
    final endpointId =
        draft.endpointId ??
        '${draft.protocol.name}-${DateTime.now().microsecondsSinceEpoch}';
    await saveWorkspaceEndpoint(
      controller().workspaceLibrary, endpointId: endpointId, existing: cards.endpoint(endpointId),
      protocol: draft.protocol, location: draft.location, displayName: draft.displayName,
      username: draft.username, secret: draft.secret, enabled: draft.enabled,
    );
    nav.savedEndpoint(endpointId);
    await refresh();
  }

  Future<void> removeEndpoint(String endpointId) async {
    if (isDisposed()) return;
    await controller().workspaceLibrary.removeEndpoint(endpointId);
    _connectionReportsByEndpoint.remove(endpointId);
    _scanProgressByEndpoint.remove(endpointId);
    nav.removedEndpoint(endpointId);
    await refresh();
  }

  Future<void> toggleEndpointEnabled(String endpointId, bool enabled) async {
    if (isDisposed()) return;
    await controller().workspaceLibrary.setEndpointEnabled(endpointId, enabled);
    await refresh();
  }

  Future<void> testEndpointConnection(String endpointId) async {
    if (isDisposed()) return;
    final endpoint = cards.endpoint(endpointId);
    if (endpoint == null) return;
    final report = await controller().workspaceLibrary.testEndpointConnection(
      endpoint,
    );
    if (isDisposed()) return;
    _connectionReportsByEndpoint[endpointId] = report;
    await refresh();
  }

  void _notifyScanChange() {
    buildEndpointModels(cards.endpoints);
    onChanged();
  }

  Future<void> scanEndpoint(String endpointId) async {
    if (isDisposed() || _scanProgressByEndpoint.containsKey(endpointId)) return;
    _scanProgressByEndpoint[endpointId] = const WorkspaceSourceScanProgress(
      statusLabel: '正在扫描片源…',
    );
    publish();
    _notifyScanChange();
    try {
      final summary = await controller().workspaceLibrary.scanEndpoint(
        endpointId,
      );
      if (!isDisposed() && summary.succeeded && (summary.relinked > 0 || summary.review > 0)) {
        controller().pushToast(
          '扫描完成，已恢复 ${summary.relinked} 个文件的关联',
          subtitle: summary.review > 0
              ? '${summary.review} 个文件需核对剧集和时间轴，请在选集中确认版本'
              : null,
        );
      }
      if (!isDisposed() && !summary.succeeded && summary.message != null) {
        controller().pushToast(
          summary.cancelled ? '已取消扫描' : '扫描失败',
          subtitle: summary.cancelled && summary.message == '已取消扫描' ? null : summary.message,
          kind: summary.cancelled ? VelaToastKind.info : VelaToastKind.warning,
        );
      }
    } finally {
      _scanProgressByEndpoint.remove(endpointId);
      if (!isDisposed()) {
        jobs.syncMatchGeneration();
        publish();
        _notifyScanChange();
        await refresh();
      }
    }
  }

  Future<void> cancelEndpointScan(String endpointId) async {
    if (isDisposed() || _scanProgressByEndpoint[endpointId]?.cancelling != false) return;
    _scanProgressByEndpoint[endpointId] = const WorkspaceSourceScanProgress(
      statusLabel: '正在取消扫描…', cancelling: true,
    );
    _notifyScanChange();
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

  SourceItemRef? _resolvePreferredSourceRef(
    String seriesCanonicalId,
    SourceItemKey? selectedKey, {
    required String? episodeKey,
  }) {
    if (selectedKey == null || episodeKey == null) return null;
    final sources = cards.sources(seriesCanonicalId);
    if (!sources.any((s) => s.key == selectedKey)) return null;
    final sameEndpoint = sources.where((s) => s.episodeKey == episodeKey &&
        s.endpointId == selectedKey.endpointId);
    // An endpoint is only an unambiguous preference if it has one edition.
    return sameEndpoint.where((s) => s.key == selectedKey).firstOrNull ??
        sameEndpoint.singleOrNull;
  }

  // A scan status change has no new catalog data. Reuse its card counts
  // and previews while refreshing the live connection and progress fields.
  void buildEndpointModels(Iterable<MediaSourceEndpoint> endpoints, [WorkspaceEndpointCards? projection]) {
    final previous = {
      if (projection == null)
        for (final m in _endpointModels) m.endpoint.endpointId: m,
    };
    _endpointModels = List.unmodifiable([
      for (final ep in endpoints)
        WorkspaceSourceEndpointModel(
          endpoint: ep,
          availability: _deriveEndpointAvailability(ep),
          seriesCount: projection?.series[ep.endpointId]?.length ?? previous[ep.endpointId]?.seriesCount ?? 0,
          episodeCount: projection?.episodes[ep.endpointId] ?? previous[ep.endpointId]?.episodeCount ?? 0,
          connectionReport: _connectionReportsByEndpoint[ep.endpointId],
          scanProgress: _scanProgressByEndpoint[ep.endpointId],
          previewSeries: projection?.series[ep.endpointId] ?? previous[ep.endpointId]?.previewSeries ?? const [],
          credentialProtected: effectiveProtocol(ep).isNetwork && ep.credentialRef != null,
        ),
    ]);
  }

  SourceItemAvailability _deriveEndpointAvailability(MediaSourceEndpoint ep) {
    if (!ep.enabled) return SourceItemAvailability.disabled;
    final report = _connectionReportsByEndpoint[ep.endpointId];
    if (report != null) {
      return switch (report.status) {
        ConnectionStatus.ok => SourceItemAvailability.available,
        ConnectionStatus.authFailed || ConnectionStatus.forbidden =>
          SourceItemAvailability.authenticationRequired,
        ConnectionStatus.notFound => SourceItemAvailability.missing,
        ConnectionStatus.unreachable ||
        ConnectionStatus.timeout ||
        ConnectionStatus.protocolError ||
        ConnectionStatus.tlsError => SourceItemAvailability.offline,
        _ => SourceItemAvailability.unknown,
      };
    }
    return ep.lastScannedAt != null
        ? SourceItemAvailability.available
        : SourceItemAvailability.unknown;
  }

  void updatePreview(String rootId, WorkspaceSeriesCardModel Function(WorkspaceSeriesCardModel) updateSeriesCard) {
    _endpointModels = List<WorkspaceSourceEndpointModel>.unmodifiable([
      for (final ep in _endpointModels)
        if (ep.previewSeries.any((s) => s.canonicalId == rootId))
          WorkspaceSourceEndpointModel(
            endpoint: ep.endpoint,
            availability: ep.availability,
            seriesCount: ep.seriesCount,
            episodeCount: ep.episodeCount,
            connectionReport: ep.connectionReport,
            scanProgress: ep.scanProgress,
            views: ep.views,
            previewSeries: [
              for (final s in ep.previewSeries) updateSeriesCard(s),
            ],
            directPlaySupported: ep.directPlaySupported,
            credentialProtected: ep.credentialProtected,
          )
        else
          ep,
    ]);
  }
}
