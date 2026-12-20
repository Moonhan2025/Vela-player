import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../media/remote/common/remote_credentials.dart';
import '../appearance_tokens_ext.dart';
import '../control_center/control_center_widgets.dart';
import '../vela_poster_card.dart';
import 'workspace_library_view.dart';
import 'workspace_models.dart';

/// Two-column media source management page (Local Directory / WebDAV / Emby /
/// Jellyfin):
/// - Left column: grouped endpoints with protocol badges, enabled status, and
///   last scan/availability indicators.
/// - Right column: endpoint details, sanitized [ConnectionReport.safeMessage],
///   incremental scan/cancel progress, library view toggles, preview posters,
///   and obscured add/edit credential forms.
/// - Visual hierarchy redline: ONLY ONE solid accent primary CTA in the top
///   right (`+ 添加片源` with `accentColor` + `onAccentColor`); all other buttons
///   are outlined/ghost secondary buttons.
/// - Remove confirmation explicitly states that original files are NOT deleted
///   and watch history & progress are preserved.
class WorkspaceSourcesView extends StatefulWidget {
  const WorkspaceSourcesView({
    super.key,
    required this.endpoints,
    required this.selectedEndpointId,
    required this.onSelectEndpoint,
    this.onSaveEndpoint,
    this.onRemoveEndpoint,
    this.onToggleEndpointEnabled,
    this.onTestConnection,
    this.onScanEndpoint,
    this.onCancelScan,
    this.onScanAll,
    this.onToggleLibraryView,
    this.onPickLocalDirectory,
    this.onPlayPreviewSeries,
    this.onOpenPreviewDrawer,
    this.onViewLibraryForEndpoint,
    this.onOpenOnlineSources,
  });

  final List<WorkspaceSourceEndpointModel> endpoints;
  final String? selectedEndpointId;
  final ValueChanged<String> onSelectEndpoint;
  final ValueChanged<WorkspaceSourceDraft>? onSaveEndpoint;
  final ValueChanged<String>? onRemoveEndpoint;
  final void Function(String endpointId, bool enabled)? onToggleEndpointEnabled;
  final ValueChanged<String>? onTestConnection;
  final ValueChanged<String>? onScanEndpoint;
  final ValueChanged<String>? onCancelScan;
  final VoidCallback? onScanAll;
  final void Function(String endpointId, String viewId, bool enabled)?
  onToggleLibraryView;
  final Future<String?> Function()? onPickLocalDirectory;
  final ValueChanged<WorkspaceSeriesCardModel>? onPlayPreviewSeries;
  final ValueChanged<WorkspaceSeriesCardModel>? onOpenPreviewDrawer;
  final ValueChanged<String>? onViewLibraryForEndpoint;
  final VoidCallback? onOpenOnlineSources;

  @override
  State<WorkspaceSourcesView> createState() => _WorkspaceSourcesViewState();
}

class _WorkspaceSourcesViewState extends State<WorkspaceSourcesView> {
  bool _formVisible = false;
  String? _editingEndpointId;
  MediaSourceProtocol _formProtocol = MediaSourceProtocol.localDirectory;
  bool _formEnabled = true;
  String? _formError;

  final TextEditingController _nameController = TextEditingController();
  final TextEditingController _locationController = TextEditingController();
  final TextEditingController _usernameController = TextEditingController();
  final TextEditingController _secretController = TextEditingController();

  WorkspaceSourceEndpointModel? get _selectedEndpoint {
    if (widget.endpoints.isEmpty) return null;
    for (final item in widget.endpoints) {
      if (item.endpoint.endpointId == widget.selectedEndpointId) return item;
    }
    return widget.endpoints.first;
  }

  @override
  void dispose() {
    _nameController.dispose();
    _locationController.dispose();
    _usernameController.dispose();
    _secretController.dispose();
    super.dispose();
  }

  void _openAddForm() {
    setState(() {
      _formVisible = true;
      _editingEndpointId = null;
      _formProtocol = MediaSourceProtocol.localDirectory;
      _formEnabled = true;
      _formError = null;
      _nameController.clear();
      _locationController.clear();
      _usernameController.clear();
      _secretController.clear();
    });
  }

  void _openEditForm(WorkspaceSourceEndpointModel model) {
    final ep = model.endpoint;
    final location = ep.baseUri.scheme == 'file'
        ? ep.baseUri.toFilePath()
        : ep.baseUri.toString();
    setState(() {
      _formVisible = true;
      _editingEndpointId = ep.endpointId;
      _formProtocol = model.effectiveProtocol;
      _formEnabled = ep.enabled;
      _formError = null;
      _nameController.text = ep.displayName;
      _locationController.text = location;
      _usernameController.clear();
      // Never echo saved secrets or passwords in plaintext.
      _secretController.clear();
    });
  }

  void _closeForm() {
    setState(() {
      _formVisible = false;
      _editingEndpointId = null;
      _formError = null;
      _secretController.clear();
    });
  }

  Future<void> _pickFolder() async {
    final picker = widget.onPickLocalDirectory;
    if (picker == null) return;
    final picked = await picker();
    if (!mounted || picked == null || picked.trim().isEmpty) return;
    setState(() {
      _locationController.text = picked;
      if (_nameController.text.trim().isEmpty) {
        final normalized = picked.replaceAll('\\', '/');
        final parts = normalized.split('/').where((s) => s.isNotEmpty).toList();
        if (parts.isNotEmpty) {
          _nameController.text = parts.last;
        }
      }
    });
  }

  void _submitForm() {
    final name = _nameController.text.trim();
    final location = _locationController.text.trim();
    if (name.isEmpty) {
      setState(() => _formError = '请输入片源名称');
      return;
    }
    if (location.isEmpty) {
      setState(
        () => _formError = _formProtocol == MediaSourceProtocol.localDirectory
            ? '请输入或选择本地目录路径'
            : '请输入服务器地址（如 https://nas.example.com）',
      );
      return;
    }
    if (_formProtocol.isNetwork) {
      final uri = Uri.tryParse(location);
      if (uri == null ||
          !uri.hasScheme ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty) {
        setState(() => _formError = '请输入有效的服务器地址，且不要在地址中拼接账号密码');
        return;
      }
    }

    final username = _usernameController.text.trim();
    final secret = _secretController.text;
    final existing = widget.endpoints.where((model) =>
        model.endpoint.endpointId == _editingEndpointId).firstOrNull?.endpoint;
    if (_formProtocol.isNetwork && existing?.credentialRef != null &&
        !matchesCredentialScope(existing!, _formProtocol, Uri.parse(location)) &&
        secret.isEmpty) {
      setState(() => _formError = '服务器或服务类型已更改，请重新输入凭据');
      return;
    }
    widget.onSaveEndpoint?.call(
      WorkspaceSourceDraft(
        endpointId: _editingEndpointId,
        protocol: _formProtocol,
        displayName: name,
        location: location,
        username: username.isEmpty ? null : username,
        secret: secret.isEmpty ? null : secret,
        enabled: _formEnabled,
      ),
    );
    _closeForm();
  }

  Future<void> _confirmRemove(WorkspaceSourceEndpointModel model) async {
    final tokens = VelaAppearanceScope.of(context);
    final confirmed = await showControlCenterDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: tokens.surfaceColor,
        shape: RoundedRectangleBorder(
          borderRadius: VelaVisualTokensFlutterX.dialogRadius,
          side: BorderSide(color: tokens.hairlineBorderColor),
        ),
        title: const Text(
          '移除片源',
          style: TextStyle(
            color: Colors.white,
            fontSize: VelaTypographyTokens.display,
            fontWeight: FontWeight.w700,
          ),
        ),
        content: Text(
          '确定移除片源「${model.endpoint.displayName}」吗？\n\n'
          '移除片源不会删除原始文件，并保留已有的历史观看与进度记录。',
          style: const TextStyle(
            color: Colors.white70,
            fontSize: VelaTypographyTokens.body,
            height: 1.5,
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          OutlinedButton(
            key: const ValueKey<String>('workspace-sources-confirm-remove'),
            style: OutlinedButton.styleFrom(
              foregroundColor: kControlCenterDanger,
              side: const BorderSide(color: kControlCenterDanger),
              shape: const RoundedRectangleBorder(
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
              ),
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('确认移除'),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      widget.onRemoveEndpoint?.call(model.endpoint.endpointId);
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final totalSeries = widget.endpoints.fold<int>(
      0,
      (sum, item) => sum + item.seriesCount,
    );
    final selected = _selectedEndpoint;
    final localEndpoints = widget.endpoints
        .where((e) => !e.effectiveProtocol.isNetwork)
        .toList(growable: false);
    final remoteEndpoints = widget.endpoints
        .where((e) => e.effectiveProtocol.isNetwork)
        .toList(growable: false);

    return ColoredBox(
      color: tokens.stageMaskColor,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(28, 20, 28, 16),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Row(
                    children: <Widget>[
                      Icon(Icons.dns_outlined, size: 20, color: tokens.accentColor),
                      const SizedBox(width: 8),
                      const Text(
                        '片源管理',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: VelaTypographyTokens.display,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(width: 14),
                      Flexible(
                        child: Text(
                          '已连接 ${widget.endpoints.length} 个片源 · 共索引 $totalSeries 部番剧',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white54,
                            fontSize: VelaTypographyTokens.label,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                if (widget.onScanAll != null) ...<Widget>[
                  OutlinedButton.icon(
                    key: const ValueKey<String>('workspace-sources-scan-all'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.white,
                      side: BorderSide(color: tokens.hairlineBorderColor),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 10,
                      ),
                      shape: const RoundedRectangleBorder(
                        borderRadius: VelaVisualTokensFlutterX.controlRadius,
                      ),
                    ),
                    onPressed: widget.onScanAll,
                    icon: const Icon(Icons.refresh_rounded, size: 16),
                    label: const Text('全部扫描'),
                  ),
                  const SizedBox(width: 10),
                ],
                // Single solid accent primary CTA across the entire page.
                FilledButton.icon(
                  key: const ValueKey<String>('workspace-sources-add-primary-cta'),
                  style: FilledButton.styleFrom(
                    backgroundColor: tokens.accentColor,
                    foregroundColor: tokens.onAccentColor,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 10,
                    ),
                    shape: const RoundedRectangleBorder(
                      borderRadius: VelaVisualTokensFlutterX.controlRadius,
                    ),
                    textStyle: const TextStyle(
                      fontSize: VelaTypographyTokens.body,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  onPressed: _openAddForm,
                  icon: const Icon(Icons.add_rounded, size: 18),
                  label: const Text('添加片源'),
                ),
              ],
            ),
          ),
          if (widget.onOpenOnlineSources != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(28, 0, 28, 14),
              child: Container(
                key: const ValueKey<String>(
                  'workspace-sources-online-rules-entry',
                ),
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 12,
                ),
                decoration: BoxDecoration(
                  color: tokens.accentColor.withValues(alpha: 0.10),
                  borderRadius: VelaVisualTokensFlutterX.cardRadius,
                  border: Border.all(
                    color: tokens.accentColor.withValues(alpha: 0.45),
                  ),
                ),
                child: Row(
                  children: <Widget>[
                    Icon(
                      Icons.travel_explore_rounded,
                      size: 22,
                      color: tokens.accentColor,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          const Text(
                            '在线播放来源 / 规则仓库',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: VelaTypographyTokens.title,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            '支持导入兼容规则或 HTTPS 仓库',
                            style: TextStyle(
                              color: Colors.white.withValues(alpha: 0.72),
                              fontSize: VelaTypographyTokens.label,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 12),
                    OutlinedButton.icon(
                      key: const ValueKey<String>(
                        'workspace-sources-online-rules-open',
                      ),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.white,
                        side: BorderSide(
                          color: tokens.accentColor.withValues(alpha: 0.75),
                        ),
                        minimumSize: const Size(0, 36),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 8,
                        ),
                        shape: const RoundedRectangleBorder(
                          borderRadius: VelaVisualTokensFlutterX.controlRadius,
                        ),
                      ),
                      onPressed: widget.onOpenOnlineSources,
                      icon: const Icon(
                        Icons.playlist_add_check_rounded,
                        size: 16,
                      ),
                      label: const Text(
                        '打开在线来源',
                        style: TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(28, 0, 28, 28),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  SizedBox(
                    width: 296,
                    child: _buildLeftList(
                      tokens,
                      localEndpoints,
                      remoteEndpoints,
                      selected,
                    ),
                  ),
                  const SizedBox(width: 18),
                  Expanded(
                    child: _formVisible
                        ? _buildFormPane(tokens)
                        : selected == null
                        ? _buildEmptyDetailPane(tokens)
                        : _buildDetailPane(tokens, selected),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLeftList(
    VelaVisualTokens tokens,
    List<WorkspaceSourceEndpointModel> localEndpoints,
    List<WorkspaceSourceEndpointModel> remoteEndpoints,
    WorkspaceSourceEndpointModel? selected,
  ) {
    return Container(
      decoration: BoxDecoration(
        color: tokens.surfaceColor,
        borderRadius: VelaVisualTokensFlutterX.cardRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: widget.endpoints.isEmpty
          ? const Center(
              child: Padding(
                padding: EdgeInsets.all(20),
                child: Text(
                  '尚未配置片源\n点击右上角「添加片源」开始',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: Colors.white54,
                    fontSize: VelaTypographyTokens.body,
                    height: 1.5,
                  ),
                ),
              ),
            )
          : ListView(
              padding: const EdgeInsets.all(14),
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Text(
                      '片源 ${widget.endpoints.length}',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: VelaTypographyTokens.title,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
                if (localEndpoints.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 12),
                  _GroupHeader(
                    icon: Icons.folder_outlined,
                    title: '本地目录',
                    count: localEndpoints.length,
                  ),
                  const SizedBox(height: 8),
                  for (final item in localEndpoints) ...<Widget>[
                    _SourceListTile(
                      key: ValueKey<String>(
                        'workspace-source-item-${item.endpoint.endpointId}',
                      ),
                      item: item,
                      selected:
                          selected?.endpoint.endpointId ==
                          item.endpoint.endpointId,
                      tokens: tokens,
                      onTap: () {
                        if (_formVisible) _closeForm();
                        widget.onSelectEndpoint(item.endpoint.endpointId);
                      },
                      onEdit: () => _openEditForm(item),
                      onRemove: () => unawaited(_confirmRemove(item)),
                    ),
                    const SizedBox(height: 8),
                  ],
                ],
                if (remoteEndpoints.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 10),
                  _GroupHeader(
                    icon: Icons.cloud_outlined,
                    title: '网络片源',
                    count: remoteEndpoints.length,
                  ),
                  const SizedBox(height: 8),
                  for (final item in remoteEndpoints) ...<Widget>[
                    _SourceListTile(
                      key: ValueKey<String>(
                        'workspace-source-item-${item.endpoint.endpointId}',
                      ),
                      item: item,
                      selected:
                          selected?.endpoint.endpointId ==
                          item.endpoint.endpointId,
                      tokens: tokens,
                      onTap: () {
                        if (_formVisible) _closeForm();
                        widget.onSelectEndpoint(item.endpoint.endpointId);
                      },
                      onEdit: () => _openEditForm(item),
                      onRemove: () => unawaited(_confirmRemove(item)),
                    ),
                    const SizedBox(height: 8),
                  ],
                ],
              ],
            ),
    );
  }

  Widget _buildEmptyDetailPane(VelaVisualTokens tokens) {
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
            const Text(
              '连接本地目录、WebDAV、Emby 或 Jellyfin',
              style: TextStyle(
                color: Colors.white,
                fontSize: VelaTypographyTokens.title,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 6),
            const Text(
              '所有登录凭据仅保留在系统加密保险箱中，不会写入媒体列表或日志。',
              style: controlCenterSecondaryText,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDetailPane(
    VelaVisualTokens tokens,
    WorkspaceSourceEndpointModel selected,
  ) {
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
                    _protocolIcon(protocol),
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
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: VelaTypographyTokens.display,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          _ProtocolTag(label: protocol.displayLabel),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 10,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: <Widget>[
                          _AvailabilityPill(item: selected),
                          if (protocol == MediaSourceProtocol.emby ||
                              protocol == MediaSourceProtocol.jellyfin)
                            Text(
                              selected.directPlaySupported
                                  ? 'Direct Play 直连'
                                  : '直连受限',
                              style: const TextStyle(
                                color: Colors.white60,
                                fontSize: VelaTypographyTokens.caption,
                              ),
                            ),
                          Text(
                            _formatPublicLocation(ep),
                            style: const TextStyle(
                              color: Colors.white54,
                              fontSize: VelaTypographyTokens.caption,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                if (widget.onToggleEndpointEnabled != null) ...<Widget>[
                  const SizedBox(width: 12),
                  ControlCenterToggle(
                    value: ep.enabled,
                    onChanged: (val) =>
                        widget.onToggleEndpointEnabled!(ep.endpointId, val),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                if (widget.onTestConnection != null && protocol.isNetwork)
                  OutlinedButton.icon(
                    key: const ValueKey<String>(
                      'workspace-sources-test-connection',
                    ),
                    style: _secondaryOutlinedStyle(tokens),
                    onPressed: () => widget.onTestConnection!(ep.endpointId),
                    icon: const Icon(Icons.wifi_tethering_rounded, size: 16),
                    label: const Text('测试连接'),
                  ),
                if (scan == null && widget.onScanEndpoint != null)
                  OutlinedButton.icon(
                    key: const ValueKey<String>('workspace-sources-scan'),
                    style: _secondaryOutlinedStyle(tokens),
                    onPressed: ep.enabled
                        ? () => widget.onScanEndpoint!(ep.endpointId)
                        : null,
                    icon: const Icon(Icons.sync_rounded, size: 16),
                    label: const Text('增量扫描'),
                  ),
                if (scan != null && widget.onCancelScan != null)
                  OutlinedButton.icon(
                    key: const ValueKey<String>(
                      'workspace-sources-cancel-scan',
                    ),
                    style: _secondaryOutlinedStyle(tokens),
                    onPressed: () => widget.onCancelScan!(ep.endpointId),
                    icon: const Icon(Icons.stop_circle_outlined, size: 16),
                    label: const Text('取消扫描'),
                  ),
                OutlinedButton.icon(
                  key: const ValueKey<String>('workspace-sources-edit'),
                  style: _secondaryOutlinedStyle(tokens),
                  onPressed: () => _openEditForm(selected),
                  icon: const Icon(Icons.edit_outlined, size: 16),
                  label: const Text('编辑'),
                ),
                OutlinedButton.icon(
                  key: const ValueKey<String>('workspace-sources-remove'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: kControlCenterDanger,
                    side: const BorderSide(color: Color(0x55FF5252)),
                    shape: const RoundedRectangleBorder(
                      borderRadius: VelaVisualTokensFlutterX.controlRadius,
                    ),
                  ),
                  onPressed: () => unawaited(_confirmRemove(selected)),
                  icon: const Icon(Icons.delete_outline_rounded, size: 16),
                  label: const Text('移除'),
                ),
              ],
            ),
            if (report != null) ...<Widget>[
              const SizedBox(height: 14),
              _ConnectionReportBanner(report: report, tokens: tokens),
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
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: VelaTypographyTokens.label,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        if (scan.totalCount != null)
                          Text(
                            '${scan.processedCount} / ${scan.totalCount}',
                            style: controlCenterSecondaryText,
                          ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(4),
                      child: LinearProgressIndicator(
                        value: scan.fraction,
                        minHeight: 4,
                        backgroundColor: Colors.white12,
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
                  child: _StatCard(
                    icon: Icons.layers_outlined,
                    label: '已索引',
                    value: '${selected.seriesCount} 部 / ${selected.episodeCount} 集',
                    tokens: tokens,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: _StatCard(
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
                  child: _StatCard(
                    icon: Icons.schedule_rounded,
                    label: '上次扫描',
                    value: _formatLastScanned(ep.lastScannedAt),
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
                  onChanged: widget.onToggleLibraryView == null
                      ? null
                      : (v) => widget.onToggleLibraryView!(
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
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: VelaTypographyTokens.title,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const Spacer(),
                  if (widget.onViewLibraryForEndpoint != null)
                    TextButton(
                      style: TextButton.styleFrom(
                        foregroundColor: tokens.accentSoftColor,
                      ),
                      onPressed: () =>
                          widget.onViewLibraryForEndpoint!(ep.endpointId),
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
                                  widget.onPlayPreviewSeries ?? (_) {},
                              onOpenDrawer:
                                  widget.onOpenPreviewDrawer ?? (_) {},
                            ),
                            onMorePressed: widget.onOpenPreviewDrawer == null
                                ? null
                                : () => widget.onOpenPreviewDrawer!(series),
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

  Widget _buildFormPane(VelaVisualTokens tokens) {
    final isEdit = _editingEndpointId != null;
    final isNetwork = _formProtocol.isNetwork;

    return Container(
      key: const ValueKey<String>('workspace-sources-form-pane'),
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
              children: <Widget>[
                Text(
                  isEdit ? '编辑片源' : '添加片源',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: VelaTypographyTokens.display,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const Spacer(),
                IconButton(
                  tooltip: '关闭',
                  icon: const Icon(Icons.close_rounded, color: Colors.white70),
                  onPressed: _closeForm,
                ),
              ],
            ),
            const SizedBox(height: 14),
            const Text(
              '协议类型',
              style: TextStyle(
                color: Colors.white70,
                fontSize: VelaTypographyTokens.label,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                for (final protocol in MediaSourceProtocol.values)
                  ChoiceChip(
                    key: ValueKey<String>(
                      'workspace-source-protocol-${protocol.name}',
                    ),
                    label: Text(protocol.displayLabel),
                    selected: _formProtocol == protocol,
                    chipAnimationStyle: controlCenterChipAnimation(tokens),
                    selectedColor: tokens.accentColor.withValues(alpha: 0.24),
                    checkmarkColor: tokens.accentColor,
                    onSelected: isEdit
                        ? null
                        : (_) => setState(() {
                              _formProtocol = protocol;
                              _formError = null;
                            }),
                  ),
              ],
            ),
            const SizedBox(height: 14),
            _buildTextField(
              tokens: tokens,
              fieldKey: const ValueKey<String>('workspace-source-name-field'),
              controller: _nameController,
              label: '片源名称',
              hintText: _formProtocol == MediaSourceProtocol.localDirectory
                  ? '例如：本地动漫收藏'
                  : '例如：家庭媒体库',
            ),
            const SizedBox(height: 12),
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: <Widget>[
                Expanded(
                  child: _buildTextField(
                    tokens: tokens,
                    fieldKey: const ValueKey<String>(
                      'workspace-source-location-field',
                    ),
                    controller: _locationController,
                    label: isNetwork ? '服务器地址' : '本地目录路径',
                    hintText: isNetwork
                        ? 'https://nas.example.com:8096'
                        : '选择本地番剧根目录',
                  ),
                ),
                if (!isNetwork && widget.onPickLocalDirectory != null) ...<Widget>[
                  const SizedBox(width: 10),
                  SizedBox(
                    height: 44,
                    child: OutlinedButton.icon(
                      style: _secondaryOutlinedStyle(tokens),
                      onPressed: _pickFolder,
                      icon: const Icon(Icons.folder_open_rounded, size: 16),
                      label: const Text('浏览'),
                    ),
                  ),
                ],
              ],
            ),
            if (isNetwork) ...<Widget>[
              const SizedBox(height: 12),
              _buildTextField(
                tokens: tokens,
                fieldKey: const ValueKey<String>(
                  'workspace-source-username-field',
                ),
                controller: _usernameController,
                label: '用户名（可选）',
                hintText: isEdit ? '同一服务器可留空保留原凭据' : '输入访问账号',
              ),
              const SizedBox(height: 12),
              _buildTextField(
                tokens: tokens,
                fieldKey: const ValueKey<String>(
                  'workspace-source-secret-field',
                ),
                controller: _secretController,
                label: _formProtocol == MediaSourceProtocol.webdav
                    ? '密码 / 应用密钥'
                    : '密码 / API 令牌',
                hintText: isEdit
                    ? '更换服务器、协议或端口需重新输入'
                    : '输入密码或令牌（仅安全存储，不明文回显）',
                obscureText: true,
              ),
            ],
            if (_formError != null) ...<Widget>[
              const SizedBox(height: 10),
              Text(
                _formError!,
                style: const TextStyle(
                  color: kControlCenterDanger,
                  fontSize: VelaTypographyTokens.label,
                ),
              ),
            ],
            const SizedBox(height: 18),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: <Widget>[
                TextButton(
                  onPressed: _closeForm,
                  child: const Text('取消'),
                ),
                const SizedBox(width: 10),
                // Secondary outlined style preserves the single solid accent CTA rule.
                OutlinedButton(
                  key: const ValueKey<String>('workspace-sources-save-button'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: tokens.accentSoftColor,
                    side: BorderSide(color: tokens.accentColor),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 18,
                      vertical: 11,
                    ),
                    shape: const RoundedRectangleBorder(
                      borderRadius: VelaVisualTokensFlutterX.controlRadius,
                    ),
                  ),
                  onPressed: _submitForm,
                  child: const Text('保存片源'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTextField({
    required VelaVisualTokens tokens,
    required Key fieldKey,
    required TextEditingController controller,
    required String label,
    required String hintText,
    bool obscureText = false,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          label,
          style: const TextStyle(
            color: Colors.white70,
            fontSize: VelaTypographyTokens.label,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 6),
        TextField(
          key: fieldKey,
          controller: controller,
          obscureText: obscureText,
          enableSuggestions: !obscureText,
          autocorrect: !obscureText,
          cursorColor: tokens.accentColor,
          style: const TextStyle(
            color: Colors.white,
            fontSize: VelaTypographyTokens.body,
          ),
          decoration: InputDecoration(
            hintText: hintText,
            hintStyle: const TextStyle(
              color: Colors.white38,
              fontSize: VelaTypographyTokens.label,
            ),
            filled: true,
            fillColor: tokens.insetSurfaceColor,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: 11,
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: VelaVisualTokensFlutterX.controlRadius,
              borderSide: BorderSide(color: tokens.hairlineBorderColor),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: VelaVisualTokensFlutterX.controlRadius,
              borderSide: BorderSide(color: tokens.accentColor),
            ),
          ),
        ),
      ],
    );
  }

  ButtonStyle _secondaryOutlinedStyle(VelaVisualTokens tokens) =>
      OutlinedButton.styleFrom(
        foregroundColor: Colors.white,
        side: BorderSide(color: tokens.hairlineBorderColor),
        shape: const RoundedRectangleBorder(
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
        ),
      );

  IconData _protocolIcon(MediaSourceProtocol protocol) => switch (protocol) {
    MediaSourceProtocol.localDirectory => Icons.folder_outlined,
    MediaSourceProtocol.webdav => Icons.cloud_outlined,
    MediaSourceProtocol.emby => Icons.play_circle_outline_rounded,
    MediaSourceProtocol.jellyfin => Icons.dns_outlined,
  };

  String _formatPublicLocation(MediaSourceEndpoint ep) {
    if (ep.baseUri.scheme == 'file') {
      return ep.baseUri.toFilePath();
    }
    return '${ep.baseUri.scheme}://${ep.baseUri.authority}${ep.baseUri.path}';
  }

  String _formatLastScanned(DateTime? timestamp) {
    if (timestamp == null) return '尚未扫描';
    final local = timestamp.toLocal();
    final month = local.month.toString().padLeft(2, '0');
    final day = local.day.toString().padLeft(2, '0');
    final hour = local.hour.toString().padLeft(2, '0');
    final min = local.minute.toString().padLeft(2, '0');
    return '$month-$day $hour:$min';
  }
}

class _GroupHeader extends StatelessWidget {
  const _GroupHeader({
    required this.icon,
    required this.title,
    required this.count,
  });

  final IconData icon;
  final String title;
  final int count;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: <Widget>[
        Icon(icon, size: 14, color: Colors.white54),
        const SizedBox(width: 6),
        Text(
          title,
          style: const TextStyle(
            color: Colors.white60,
            fontSize: VelaTypographyTokens.label,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(width: 6),
        Text(
          '$count',
          style: const TextStyle(
            color: Colors.white38,
            fontSize: VelaTypographyTokens.caption,
          ),
        ),
      ],
    );
  }
}

class _SourceListTile extends StatelessWidget {
  const _SourceListTile({
    super.key,
    required this.item,
    required this.selected,
    required this.tokens,
    required this.onTap,
    required this.onEdit,
    required this.onRemove,
  });

  final WorkspaceSourceEndpointModel item;
  final bool selected;
  final VelaVisualTokens tokens;
  final VoidCallback onTap;
  final VoidCallback onEdit;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final ep = item.endpoint;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
          decoration: BoxDecoration(
            color: selected
                ? tokens.accentColor.withValues(alpha: 0.14)
                : tokens.insetSurfaceColor,
            borderRadius: VelaVisualTokensFlutterX.controlRadius,
            border: Border.all(
              color: selected
                  ? tokens.accentColor.withValues(alpha: 0.72)
                  : tokens.hairlineBorderColor,
            ),
          ),
          child: Row(
            children: <Widget>[
              Icon(
                switch (item.effectiveProtocol) {
                  MediaSourceProtocol.localDirectory => Icons.folder_outlined,
                  MediaSourceProtocol.webdav => Icons.cloud_outlined,
                  MediaSourceProtocol.emby => Icons.play_circle_outline_rounded,
                  MediaSourceProtocol.jellyfin => Icons.dns_outlined,
                },
                size: 18,
                color: selected ? tokens.accentSoftColor : Colors.white70,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      ep.displayName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: VelaTypographyTokens.body,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '${item.effectiveProtocol.shortLabel} · ${_availabilityLabel(item)} · ${item.seriesCount} 部',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white54,
                        fontSize: VelaTypographyTokens.caption,
                      ),
                    ),
                  ],
                ),
              ),
              ControlCenterActionMenu<String>(
                tooltip: '片源操作',
                onSelected: (action) {
                  if (action == 'edit') onEdit();
                  if (action == 'remove') onRemove();
                },
                itemBuilder: (_) => const <PopupMenuEntry<String>>[
                  PopupMenuItem(value: 'edit', child: Text('编辑')),
                  PopupMenuItem(value: 'remove', child: Text('移除')),
                ],
                child: const Padding(
                  padding: EdgeInsets.all(6),
                  child: Icon(
                    Icons.more_horiz_rounded,
                    size: 16,
                    color: Colors.white54,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ProtocolTag extends StatelessWidget {
  const _ProtocolTag({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: const Color(0x14FFFFFF),
        borderRadius: VelaVisualTokensFlutterX.badgeRadius,
        border: Border.all(color: const Color(0x26FFFFFF)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
        child: Text(
          label,
          style: const TextStyle(
            color: Colors.white70,
            fontSize: VelaTypographyTokens.caption,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}

String _availabilityLabel(WorkspaceSourceEndpointModel item) {
  if (!item.endpoint.enabled) return SourceItemAvailability.disabled.displayLabel;
  if (item.connectionReport?.status == ConnectionStatus.forbidden) {
    return '无访问权限';
  }
  return item.availability.displayLabel;
}

class _AvailabilityPill extends StatelessWidget {
  const _AvailabilityPill({required this.item});

  final WorkspaceSourceEndpointModel item;

  @override
  Widget build(BuildContext context) {
    final availability = item.endpoint.enabled
        ? item.availability
        : SourceItemAvailability.disabled;
    final color = switch (availability) {
      SourceItemAvailability.available => const Color(0xFF4ADE80),
      SourceItemAvailability.authenticationRequired ||
      SourceItemAvailability.offline ||
      SourceItemAvailability.missing => kControlCenterWarning,
      SourceItemAvailability.disabled ||
      SourceItemAvailability.unknown => Colors.white38,
    };

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Container(
          width: 7,
          height: 7,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 5),
        Text(
          _availabilityLabel(item),
          style: const TextStyle(
            color: Colors.white70,
            fontSize: VelaTypographyTokens.caption,
          ),
        ),
      ],
    );
  }
}

class _ConnectionReportBanner extends StatelessWidget {
  const _ConnectionReportBanner({
    required this.report,
    required this.tokens,
  });

  final ConnectionReport report;
  final VelaVisualTokens tokens;

  @override
  Widget build(BuildContext context) {
    final color = report.ok ? const Color(0xFF4ADE80) : kControlCenterWarning;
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
        color: color.withValues(alpha: 0.10),
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        children: <Widget>[
          Icon(
            report.ok ? Icons.check_circle_outline_rounded : Icons.error_outline,
            size: 16,
            color: color,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              parts.join(' · '),
              style: const TextStyle(
                color: Colors.white,
                fontSize: VelaTypographyTokens.label,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _StatCard extends StatelessWidget {
  const _StatCard({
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
              Icon(icon, size: 15, color: Colors.white54),
              const SizedBox(width: 6),
              Text(label, style: controlCenterSecondaryText),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Colors.white,
              fontSize: VelaTypographyTokens.body,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }
}
