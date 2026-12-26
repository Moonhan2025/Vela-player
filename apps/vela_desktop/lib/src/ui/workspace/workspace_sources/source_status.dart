// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../appearance_tokens_ext.dart';
import '../../control_center/control_center_widgets.dart';
import '../workspace_models.dart';

ButtonStyle secondaryOutlinedStyle(VelaVisualTokens tokens) =>
    OutlinedButton.styleFrom(
      foregroundColor: tokens.textPrimaryColor,
      side: BorderSide(color: tokens.hairlineBorderColor),
      shape: const RoundedRectangleBorder(
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
      ),
    );

IconData protocolIcon(MediaSourceProtocol protocol) => switch (protocol) {
  MediaSourceProtocol.localDirectory => Icons.folder_outlined,
  MediaSourceProtocol.webdav => Icons.cloud_outlined,
  MediaSourceProtocol.emby => Icons.play_circle_outline_rounded,
  MediaSourceProtocol.jellyfin => Icons.dns_outlined,
};

String formatPublicLocation(MediaSourceEndpoint ep) {
  if (ep.baseUri.scheme == 'file') {
    return ep.baseUri.toFilePath();
  }
  return '${ep.baseUri.scheme}://${ep.baseUri.authority}${ep.baseUri.path}';
}

String formatLastScanned(DateTime? timestamp) {
  if (timestamp == null) return '尚未扫描';
  final local = timestamp.toLocal();
  final month = local.month.toString().padLeft(2, '0');
  final day = local.day.toString().padLeft(2, '0');
  final hour = local.hour.toString().padLeft(2, '0');
  final min = local.minute.toString().padLeft(2, '0');
  return '$month-$day $hour:$min';
}

class ProtocolTag extends StatelessWidget {
  const ProtocolTag({super.key, required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: tokens.controlFillColor,
        borderRadius: VelaVisualTokensFlutterX.badgeRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
        child: Text(
          label,
          style: TextStyle(
            color: tokens.textSecondaryColor,
            fontSize: VelaTypographyTokens.caption,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}

String availabilityLabel(WorkspaceSourceEndpointModel item) {
  if (!item.endpoint.enabled) return SourceItemAvailability.disabled.displayLabel;
  if (item.connectionReport?.status == ConnectionStatus.forbidden) {
    return '无访问权限';
  }
  return item.availability.displayLabel;
}

class AvailabilityPill extends StatelessWidget {
  const AvailabilityPill({super.key, required this.item});

  final WorkspaceSourceEndpointModel item;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final availability = item.endpoint.enabled
        ? item.availability
        : SourceItemAvailability.disabled;
    final color = switch (availability) {
      SourceItemAvailability.available => Color(VelaAccentPalette.emeraldMint.primaryArgb),
      SourceItemAvailability.authenticationRequired ||
      SourceItemAvailability.offline ||
      SourceItemAvailability.missing => kControlCenterWarning,
      SourceItemAvailability.disabled ||
      SourceItemAvailability.unknown => tokens.textMutedColor,
    };

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Container(
          width: 7,
          height: 7,
          decoration: BoxDecoration(color: tokens.statusFg(color), shape: BoxShape.circle),
        ),
        const SizedBox(width: 5),
        Text(
          availabilityLabel(item),
          style: TextStyle(
            color: tokens.textSecondaryColor,
            fontSize: VelaTypographyTokens.caption,
          ),
        ),
      ],
    );
  }
}

class ConnectionReportBanner extends StatelessWidget {
  const ConnectionReportBanner({
    super.key,
    required this.report,
    required this.tokens,
  });

  final ConnectionReport report;
  final VelaVisualTokens tokens;

  @override
  Widget build(BuildContext context) {
    final status = tokens.statusColors(
      report.ok ? Color(VelaAccentPalette.emeraldMint.primaryArgb) : kControlCenterWarning,
    );
    final parts = <String>[
      report.safeMessage,
      if (report.serverName != null) report.serverName!,
      if (report.serverVersion != null) report.serverVersion!,
      if (report.latencyMs != null) '${report.latencyMs} ms',
    ];
    return Container(
      key: const ValueKey<String>('workspace-sources-connection-report'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: status.bg,
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(color: status.border),
      ),
      child: Row(
        children: <Widget>[
          Icon(
            report.ok ? Icons.check_circle_outline_rounded : Icons.error_outline,
            size: 16,
            color: status.fg,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              parts.join(' · '),
              style: TextStyle(
                color: tokens.textPrimaryColor,
                fontSize: VelaTypographyTokens.label,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class StatCard extends StatelessWidget {
  const StatCard({
    super.key,
    required this.icon,
    required this.label,
    required this.value,
    required this.tokens,
  });

  final IconData icon;
  final String label;
  final String value;
  final VelaVisualTokens tokens;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: tokens.insetSurfaceColor,
        borderRadius: VelaVisualTokensFlutterX.cardRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(icon, size: 15, color: tokens.textMutedColor),
              const SizedBox(width: 6),
              Text(label, style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor)),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: tokens.textPrimaryColor,
              fontSize: VelaTypographyTokens.body,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }
}
