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
  ValueChanged<String>? onConfirmMissingEndpoint,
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
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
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
                ConnectionTestButton(
                  key: ValueKey(ep.endpointId),
                  item: selected,
                  onTest: onTestConnection,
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
              if (scan == null &&
                  selected.pendingMissingCount > 0 &&
                  onConfirmMissingEndpoint != null)
                OutlinedButton.icon(
                  key: const ValueKey<String>(
                    'workspace-sources-confirm-missing',
                  ),
                  style: secondaryOutlinedStyle(tokens),
                  onPressed: ep.enabled
                      ? () => onConfirmMissingEndpoint(ep.endpointId)
                      : null,
                  icon: const Icon(Icons.fact_check_outlined, size: 16),
                  label: Text('分批核对缺失 (${selected.pendingMissingCount})'),
                ),
              if (scan != null && onCancelScan != null)
                OutlinedButton.icon(
                  key: const ValueKey<String>(
                    'workspace-sources-cancel-scan',
                  ),
                  style: secondaryOutlinedStyle(tokens),
                  onPressed: scan.cancelling ? null : () => onCancelScan(ep.endpointId),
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
          if (report != null && ep.enabled) ...<Widget>[
            const SizedBox(height: 12),
            Semantics(
              liveRegion: true,
              child: report.ok
                  ? _buildConnectionReport(report, tokens)
                  : ConnectionReportBanner(
                      report: report,
                      tokens: tokens,
                      hasIndex: selected.seriesCount > 0 || selected.episodeCount > 0,
                    ),
            ),
          ],
          if (scan == null && selected.pendingMissingCount > 0) ...<Widget>[
            const SizedBox(height: 12),
            Semantics(
              liveRegion: true,
              child: Text(
                selected.pendingMissingCount > 64
                    ? '检测到 ${selected.pendingMissingCount} 项未见记录（超过单次核对上限 64 项），已保留原记录，请检查片源目录。'
                    : '检测到 ${selected.pendingMissingCount} 项未见记录，已保留原记录；点击「分批核对缺失 (${selected.pendingMissingCount})」按每批 4 项安全确认。',
                key: const ValueKey<String>(
                  'workspace-sources-pending-missing-hint',
                ),
                style: TextStyle(
                  color: tokens.statusFg(kControlCenterWarning),
                  fontSize: VelaTypographyTokens.caption,
                ),
              ),
            ),
          ],
          if (scan != null) ...<Widget>[
            const SizedBox(height: 14),
            Semantics(liveRegion: true, child: _buildActiveScanCard(scan, tokens)),
          ],
          const SizedBox(height: 14),
          _buildStatsStrip(selected, ep, protocol, tokens),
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
                  '片库预览',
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

Widget _buildConnectionReport(ConnectionReport report, VelaVisualTokens tokens) {
  final parts = <String>[
    report.safeMessage,
    if (report.serverName != null) report.serverName!,
    if (report.serverVersion != null) report.serverVersion!,
    if (report.latencyMs != null) '${report.latencyMs} ms',
  ];
  final mutedSuccess = Color.lerp(
    tokens.statusFg(Color(VelaAccentPalette.emeraldMint.primaryArgb)),
    tokens.textMutedColor,
    tokens.isLight ? 0.35 : 0.45,
  )!;
  return Padding(
    key: const ValueKey<String>('workspace-sources-connection-report'),
    padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
    child: Row(
      children: <Widget>[
        Icon(Icons.check_circle_outline_rounded, size: 15, color: mutedSuccess),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            parts.join(' · '),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: tokens.textSecondaryColor,
              fontSize: VelaTypographyTokens.caption,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
      ],
    ),
  );
}

Widget _buildActiveScanCard(
  WorkspaceSourceScanProgress scan,
  VelaVisualTokens tokens,
) {
  final bg = tokens.isLight
      ? tokens.accentSelectedBgColor
      : Color.alphaBlend(
          tokens.accentColor.withValues(alpha: .10),
          tokens.elevatedSurfaceColor,
        );
  final border = tokens.isLight
      ? tokens.accentSubtleBorderColor
      : tokens.accentColor.withValues(alpha: .42);
  final readout = <String>[
    if (scan.totalCount != null) '${scan.processedCount} / ${scan.totalCount}',
    if (scan.fraction != null) '${(scan.fraction! * 100).round()}%',
  ].join(' · ');
  return ControlCenterCard(
    key: const ValueKey<String>('workspace-sources-active-scan-card'),
    color: bg,
    borderColor: border,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            Icon(Icons.sync_rounded, size: 16, color: tokens.focusRingColor),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                scan.statusLabel,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: tokens.textPrimaryColor,
                  fontSize: VelaTypographyTokens.body,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            if (readout.isNotEmpty) ...<Widget>[
              const SizedBox(width: 8),
              Text(
                readout,
                style: TextStyle(
                  color: tokens.focusRingColor,
                  fontSize: VelaTypographyTokens.label,
                  fontWeight: FontWeight.w600,
                  fontFeatures: const <FontFeature>[
                    FontFeature.tabularFigures(),
                  ],
                ),
              ),
            ],
          ],
        ),
        const SizedBox(height: 10),
        ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: LinearProgressIndicator(
            value: scan.fraction,
            minHeight: 6,
            backgroundColor: tokens.isLight
                ? tokens.surfaceColor.withValues(alpha: .78)
                : tokens.controlHoverFillColor,
            valueColor: AlwaysStoppedAnimation<Color>(tokens.actionAccentColor),
          ),
        ),
      ],
    ),
  );
}

Widget _buildStatsStrip(
  WorkspaceSourceEndpointModel selected,
  MediaSourceEndpoint ep,
  MediaSourceProtocol protocol,
  VelaVisualTokens tokens,
) {
  final divider = Container(
    width: 1,
    height: 28,
    margin: const EdgeInsets.symmetric(horizontal: 14),
    color: tokens.subtleDividerColor,
  );
  return Container(
    key: const ValueKey<String>('workspace-sources-stats-strip'),
    padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 2),
    decoration: BoxDecoration(
      border: Border(
        top: BorderSide(color: tokens.subtleDividerColor),
        bottom: BorderSide(color: tokens.subtleDividerColor),
      ),
    ),
    child: Row(
      children: <Widget>[
        Expanded(
          child: _buildFlatStat(
            icon: Icons.layers_outlined,
            label: '已索引',
            value: '${selected.seriesCount} 部 / ${selected.episodeCount} 集',
            tokens: tokens,
          ),
        ),
        divider,
        Expanded(
          child: _buildFlatStat(
            icon: Icons.verified_user_outlined,
            label: '凭据保护',
            value: protocol.isNetwork
                ? (selected.credentialProtected ? '系统加密存储' : '匿名访问')
                : '本地只读访问',
            tokens: tokens,
          ),
        ),
        divider,
        Expanded(
          child: _buildFlatStat(
            icon: Icons.schedule_rounded,
            label: '上次扫描',
            value: formatLastScanned(ep.lastScannedAt),
            tokens: tokens,
          ),
        ),
      ],
    ),
  );
}

Widget _buildFlatStat({
  required IconData icon,
  required String label,
  required String value,
  required VelaVisualTokens tokens,
}) {
  return Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    mainAxisSize: MainAxisSize.min,
    children: <Widget>[
      Row(
        children: <Widget>[
          Icon(icon, size: 13, color: tokens.iconMutedColor),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: tokens.textMutedColor,
                fontSize: VelaTypographyTokens.caption,
              ),
            ),
          ),
        ],
      ),
      const SizedBox(height: 4),
      Text(
        value,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          color: tokens.textPrimaryColor,
          fontSize: VelaTypographyTokens.body,
          fontWeight: FontWeight.w600,
          fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
        ),
      ),
    ],
  );
}
