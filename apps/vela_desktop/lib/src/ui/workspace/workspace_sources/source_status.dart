import 'dart:async';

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

SourceItemAvailability _displayAvailability(WorkspaceSourceEndpointModel item) {
  if (!item.endpoint.enabled) return SourceItemAvailability.disabled;
  if (!item.effectiveProtocol.isNetwork) return item.availability;
  // A previous scan can populate the index without a current probe.
  return switch (item.connectionReport?.ok) {
    true => SourceItemAvailability.available,
    false => SourceItemAvailability.offline,
    null when item.availability == SourceItemAvailability.available => SourceItemAvailability.unknown,
    null => item.availability,
  };
}

String availabilityLabel(WorkspaceSourceEndpointModel item) {
  if (!item.endpoint.enabled || !item.effectiveProtocol.isNetwork) {
    return _displayAvailability(item).displayLabel;
  }
  final report = item.connectionReport;
  if (report == null) {
    return item.availability == SourceItemAvailability.unknown
        ? '未连接'
        : _displayAvailability(item).displayLabel;
  }
  return switch (report.status) {
    ConnectionStatus.forbidden => '无访问权限',
    ConnectionStatus.authFailed => '需要认证',
    ConnectionStatus.ok when item.scanProgress?.cancelling == true => '已连接 · 取消中',
    ConnectionStatus.ok when item.scanProgress != null => '已连接 · 扫描中',
    ConnectionStatus.ok when item.endpoint.lastScannedAt == null &&
        item.seriesCount == 0 && item.episodeCount == 0 => '已连接 · 尚未扫描',
    ConnectionStatus.ok when item.seriesCount == 0 && item.episodeCount == 0 =>
      '已连接 · 暂无索引',
    ConnectionStatus.ok => '已连接',
    _ => '连接失败',
  };
}

class AvailabilityPill extends StatelessWidget {
  const AvailabilityPill({super.key, required this.item});

  final WorkspaceSourceEndpointModel item;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final color = switch (_displayAvailability(item)) {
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
    this.hasIndex = false,
    required this.tokens,
  });

  final ConnectionReport report;
  final bool hasIndex;
  final VelaVisualTokens tokens;

  @override
  Widget build(BuildContext context) {
    final status = tokens.statusColors(
      report.ok ? Color(VelaAccentPalette.emeraldMint.primaryArgb) : kControlCenterWarning,
    );
    final parts = <String>[
      report.safeMessage,
      if (!report.ok && hasIndex) '当前显示已有索引',
      if (report.status == ConnectionStatus.authFailed) '请检查账号或令牌',
      if (report.status == ConnectionStatus.timeout ||
          report.status == ConnectionStatus.unreachable) '请检查网络和服务器地址',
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

/// A synchronous host reports completion only through a new connection report.
class ConnectionTestButton extends StatefulWidget {
  const ConnectionTestButton({
    super.key,
    required this.item,
    required this.onTest,
  });

  final WorkspaceSourceEndpointModel item;
  final ValueChanged<String> onTest;

  @override
  State<ConnectionTestButton> createState() => _ConnectionTestButtonState();
}

class _ConnectionTestButtonState extends State<ConnectionTestButton> {
  Timer? _pending;
  String? _notice;

  @override
  void didUpdateWidget(ConnectionTestButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    final old = oldWidget.item;
    final item = widget.item;
    if (!identical(old.connectionReport, item.connectionReport) ||
        old.endpoint.baseUri != item.endpoint.baseUri ||
        old.endpoint.enabled != item.endpoint.enabled ||
        old.endpoint.credentialRef != item.endpoint.credentialRef ||
        old.effectiveProtocol != item.effectiveProtocol) {
      _pending?.cancel();
      _pending = null;
      _notice = null;
    }
  }

  @override
  void dispose() {
    _pending?.cancel();
    super.dispose();
  }

  Future<void> _test() async {
    if (!mounted || _pending != null || !widget.item.endpoint.enabled) return;
    final test = widget.onTest;
    final id = widget.item.endpoint.endpointId;
    late final Timer request;
    void stop(String message) {
      if (!mounted || _pending != request) return;
      request.cancel();
      setState(() {
        _pending = null;
        _notice = message;
      });
    }

    request = Timer(const Duration(seconds: 30), () => stop('未收到结果，重试'));
    setState(() => _pending = request);
    try {
      if (test is Future<void> Function(String)) {
        await test(id);
      } else {
        test(id);
      }
    } catch (_) {
      stop('测试失败，重试');
    }
  }

  @override
  Widget build(BuildContext context) {
    final retry = widget.item.connectionReport?.ok == false;
    return OutlinedButton.icon(
      key: const ValueKey<String>('workspace-sources-test-connection'),
      style: secondaryOutlinedStyle(VelaAppearanceScope.of(context)),
      onPressed: _pending == null && widget.item.endpoint.enabled ? _test : null,
      icon: const Icon(Icons.wifi_tethering_rounded, size: 16),
      label: Text(_pending != null ? '测试中…' : _notice ?? (retry ? '重试连接' : '测试连接')),
    );
  }
}
