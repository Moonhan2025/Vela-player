// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../appearance_tokens_ext.dart';
import '../../control_center/control_center_widgets.dart';
import '../../vela_poster_card.dart';
import '../workspace_library_view.dart';
import '../workspace_models.dart';
import 'source_status.dart';

Widget buildEmptyDetailPane(VelaVisualTokens tokens) {
  return Container(
    decoration: BoxDecoration(
      color: tokens.surfaceColor,
      borderRadius: VelaVisualTokensFlutterX.cardRadius,
      border: Border.all(color: tokens.hairlineBorderColor),
    ),
    child: Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(Icons.storage_outlined, size: 36, color: tokens.accentColor),
          const SizedBox(height: 10),
          Text(
            '连接本地目录、WebDAV、Emby 或 Jellyfin',
            style: TextStyle(
              color: tokens.textPrimaryColor,
              fontSize: VelaTypographyTokens.title,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '所有登录凭据仅保留在系统加密保险箱中，不会写入媒体列表或日志。',
            style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor),
          ),
        ],
      ),
    ),
  );
}

Widget buildDetailPane(
  VelaVisualTokens tokens,
  WorkspaceSourceEndpointModel selected, {
  required VoidCallback edit,
  required VoidCallback remove,
  required void Function(String, bool)? onToggleEndpointEnabled,
  required ValueChanged<String>? onTestConnection,
  required ValueChanged<String>? onScanEndpoint,
  required ValueChanged<String>? onCancelScan,
  required void Function(String, String, bool)? onToggleLibraryView,
  required ValueChanged<String>? onViewLibraryForEndpoint,
  required ValueChanged<WorkspaceSeriesCardModel>? onPlayPreviewSeries,
  required ValueChanged<WorkspaceSeriesCardModel>? onOpenPreviewDrawer,
}) {
  final ep = selected.endpoint;
  final protocol = selected.effectiveProtocol;
  final scan = selected.scanProgress;
  final report = selected.connectionReport;

  return Container(
    decoration: BoxDecoration(
      color: tokens.surfaceColor,
      borderRadius: VelaVisualTokensFlutterX.cardRadius,
      border: Border.all(color: tokens.hairlineBorderColor),
    ),
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: tokens.insetSurfaceColor,
                  borderRadius: VelaVisualTokensFlutterX.controlRadius,
                  border: Border.all(color: tokens.hairlineBorderColor),
                ),
                child: Icon(
                  protocolIcon(protocol),
                  color: tokens.accentColor,
                  size: 22,
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Flexible(
                          child: Text(
                            ep.displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: tokens.textPrimaryColor,
                              fontSize: VelaTypographyTokens.display,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        ProtocolTag(label: protocol.displayLabel),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 10,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        AvailabilityPill(item: selected),
                        if (protocol == MediaSourceProtocol.emby ||
                            protocol == MediaSourceProtocol.jellyfin)
                          Text(
                            selected.directPlaySupported
                                ? 'Direct Play 直连'
                                : '直连受限',
                            style: TextStyle(
                              color: tokens.textSecondaryColor,
                              fontSize: VelaTypographyTokens.caption,
                            ),
                          ),
                        Text(
                          formatPublicLocation(ep),
                          style: TextStyle(
                            color: tokens.textMutedColor,
                            fontSize: VelaTypographyTokens.caption,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              if (onToggleEndpointEnabled != null) ...<Widget>[
                const SizedBox(width: 12),
                ControlCenterToggle(
                  value: ep.enabled,
                  onChanged: (val) =>
                      onToggleEndpointEnabled(ep.endpointId, val),
                ),
              ],
            ],
          ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              if (onTestConnection != null && protocol.isNetwork)
                OutlinedButton.icon(
                  key: const ValueKey<String>(
                    'workspace-sources-test-connection',
                  ),
                  style: secondaryOutlinedStyle(tokens),
                  onPressed: () => onTestConnection(ep.endpointId),
                  icon: const Icon(Icons.wifi_tethering_rounded, size: 16),
                  label: const Text('测试连接'),
                ),
              if (scan == null && onScanEndpoint != null)
                OutlinedButton.icon(
                  key: const ValueKey<String>('workspace-sources-scan'),
                  style: secondaryOutlinedStyle(tokens),
                  onPressed: ep.enabled
                      ? () => onScanEndpoint(ep.endpointId)
                      : null,
                  icon: const Icon(Icons.sync_rounded, size: 16),
                  label: const Text('增量扫描'),
                ),
              if (scan != null && onCancelScan != null)
                OutlinedButton.icon(
                  key: const ValueKey<String>(
                    'workspace-sources-cancel-scan',
                  ),
                  style: secondaryOutlinedStyle(tokens),
                  onPressed: () => onCancelScan(ep.endpointId),
                  icon: const Icon(Icons.stop_circle_outlined, size: 16),
                  label: const Text('取消扫描'),
                ),
              OutlinedButton.icon(
                key: const ValueKey<String>('workspace-sources-edit'),
                style: secondaryOutlinedStyle(tokens),
                onPressed: edit,
                icon: const Icon(Icons.edit_outlined, size: 16),
                label: const Text('编辑'),
              ),
              OutlinedButton.icon(
                key: const ValueKey<String>('workspace-sources-remove'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: tokens.statusFg(tokens.dangerColor),
                  side: BorderSide(color: tokens.statusBorder(tokens.dangerColor)),
                  shape: const RoundedRectangleBorder(
                    borderRadius: VelaVisualTokensFlutterX.controlRadius,
                  ),
                ),
                onPressed: remove,
                icon: const Icon(Icons.delete_outline_rounded, size: 16),
                label: const Text('移除'),
              ),
            ],
          ),
          if (report != null) ...<Widget>[
            const SizedBox(height: 14),
            ConnectionReportBanner(report: report, tokens: tokens),
          ],
          if (scan != null) ...<Widget>[
            const SizedBox(height: 14),
            ControlCenterCard(
              color: tokens.insetSurfaceColor,
              borderColor: tokens.hairlineBorderColor,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          scan.statusLabel,
                          style: TextStyle(
                            color: tokens.textPrimaryColor,
                            fontSize: VelaTypographyTokens.label,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      if (scan.totalCount != null)
                        Text(
                          '${scan.processedCount} / ${scan.totalCount}',
                          style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor),
                        ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      value: scan.fraction,
                      minHeight: 4,
                      backgroundColor: tokens.controlHoverFillColor,
                      valueColor: AlwaysStoppedAnimation<Color>(
                        tokens.accentColor,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 16),
          Row(
            children: <Widget>[
              Expanded(
                child: StatCard(
                  icon: Icons.layers_outlined,
                  label: '已索引',
                  value: '${selected.seriesCount} 部 / ${selected.episodeCount} 集',
                  tokens: tokens,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: StatCard(
                  icon: Icons.verified_user_outlined,
                  label: '凭据保护',
                  value: protocol.isNetwork
                      ? (selected.credentialProtected ? '系统加密存储' : '匿名访问')
                      : '本地只读访问',
                  tokens: tokens,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: StatCard(
                  icon: Icons.schedule_rounded,
                  label: '上次扫描',
                  value: formatLastScanned(ep.lastScannedAt),
                  tokens: tokens,
                ),
              ),
            ],
          ),
          if (selected.views.isNotEmpty) ...<Widget>[
            const SizedBox(height: 18),
            const ControlCenterSectionTitle(title: '同步到番剧库'),
            for (final view in selected.views) ...<Widget>[
              ControlCenterSwitchRow(
                label: view.title,
                description: view.itemCount != null
                    ? '包含 ${view.itemCount} 个条目'
                    : null,
                value: view.enabled,
                color: tokens.insetSurfaceColor,
                borderColor: tokens.hairlineBorderColor,
                onChanged: onToggleLibraryView == null
                    ? null
                    : (v) => onToggleLibraryView(
                        ep.endpointId,
                        view.viewId,
                        v,
                      ),
              ),
              const SizedBox(height: 8),
            ],
          ],
          if (selected.previewSeries.isNotEmpty) ...<Widget>[
            const SizedBox(height: 16),
            Row(
              children: <Widget>[
                Text(
                  '片库预览  共 ${selected.seriesCount} 部',
                  style: TextStyle(
                    color: tokens.textPrimaryColor,
                    fontSize: VelaTypographyTokens.title,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const Spacer(),
                if (onViewLibraryForEndpoint != null)
                  TextButton(
                    style: TextButton.styleFrom(
                      foregroundColor: tokens.focusRingColor,
                    ),
                    onPressed: () =>
                        onViewLibraryForEndpoint(ep.endpointId),
                    child: const Text('在番剧库查看全部 ›'),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            LayoutBuilder(
              builder: (context, constraints) {
                const gap = 12.0;
                final cols = constraints.maxWidth >= 700 ? 4 : 3;
                final width =
                    (constraints.maxWidth - gap * (cols - 1)) / cols;
                return Wrap(
                  spacing: gap,
                  runSpacing: gap,
                  children: <Widget>[
                    for (final series in selected.previewSeries.take(cols))
                      SizedBox(
                        width: width,
                        child: VelaPosterCard(
                          title: series.title,
                          subtitle: series.librarySubtitle,
                          posterFile: series.posterFile,
                          fallbackThumbnailFile:
                              series.fallbackThumbnailFile,
                          gradientPlaceholder: series.gradientPlaceholder,
                          progress: null,
                          onTap: () => handleWorkspaceSeriesTap(
                            context,
                            item: series,
                            onPlaySeries:
                                onPlayPreviewSeries ?? (_) {},
                            onOpenDrawer:
                                onOpenPreviewDrawer ?? (_) {},
                          ),
                          onMorePressed: onOpenPreviewDrawer == null
                              ? null
                              : () => onOpenPreviewDrawer(series),
                        ),
                      ),
                  ],
                );
              },
            ),
          ],
        ],
      ),
    ),
  );
}
