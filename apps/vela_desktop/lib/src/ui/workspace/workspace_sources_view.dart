import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../app/stream_play/management_index.dart' show matchesCredentialScope;
import '../appearance_tokens_ext.dart';
import '../control_center/control_center_widgets.dart';
import 'workspace_models.dart';
import 'workspace_sources/source_detail.dart';
import 'workspace_sources/source_form.dart';
import 'workspace_sources/source_list.dart';

/// Two-column media source management page (Local Directory / WebDAV / Emby /
/// Jellyfin):
/// - Left column: grouped endpoints with protocol badges, enabled status, and
///   last scan/availability indicators.
/// - Right column: endpoint details, sanitized [ConnectionReport.safeMessage],
///   incremental scan/cancel progress, library view toggles, preview posters,
///   and obscured add/edit credential forms.
/// - Visual hierarchy redline: ONLY ONE solid accent primary CTA in the top
///   right (`+ 添加片源` with `actionAccentColor` + `onActionAccentColor`); all other buttons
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
    this.onConfirmMissingEndpoint,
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
  final ValueChanged<String>? onConfirmMissingEndpoint;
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
        title: Text(
          '移除片源',
          style: TextStyle(
            color: tokens.textPrimaryColor,
            fontSize: VelaTypographyTokens.display,
            fontWeight: FontWeight.w700,
          ),
        ),
        content: Text(
          '确定移除片源「${model.endpoint.displayName}」吗？\n\n'
          '移除片源不会删除原始文件，并保留已有的历史观看与进度记录。',
          style: TextStyle(
            color: tokens.textSecondaryColor,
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
              foregroundColor: tokens.statusFg(tokens.dangerColor),
              side: BorderSide(color: tokens.statusBorder(tokens.dangerColor)),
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
      color: tokens.canvasColor.withValues(alpha: 0),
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
                      Text(
                        '片源管理',
                        style: TextStyle(
                          color: tokens.textPrimaryColor,
                          fontSize: VelaTypographyTokens.display,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(width: 14),
                      Flexible(
                        child: Text(
                          '已配置 ${widget.endpoints.length} 个片源 · 共索引 $totalSeries 部番剧',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: tokens.textMutedColor,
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
                      fixedSize: const Size.fromHeight(36),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      minimumSize: const Size(0, 36),
                      foregroundColor: tokens.textPrimaryColor,
                      side: BorderSide(color: tokens.hairlineBorderColor),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 0,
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
                    fixedSize: const Size.fromHeight(36),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    minimumSize: const Size(0, 36),
                    backgroundColor: tokens.actionAccentColor,
                    foregroundColor: tokens.onActionAccentColor,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 0,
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
                          Text(
                            '在线播放来源 / 规则仓库',
                            style: TextStyle(
                              color: tokens.textPrimaryColor,
                              fontSize: VelaTypographyTokens.title,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            '支持导入兼容规则或 HTTPS 仓库',
                            style: TextStyle(
                              color: tokens.textSecondaryColor,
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
                        foregroundColor: tokens.textPrimaryColor,
                        side: BorderSide(
                          color: tokens.accentColor.withValues(alpha: 0.75),
                        ),
                        minimumSize: const Size(0, 36),
                        fixedSize: const Size.fromHeight(36),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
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
                    child: buildLeftList(
                      tokens,
                      localEndpoints,
                      remoteEndpoints,
                      selected,
                      endpointCount: widget.endpoints.length,
                      selectEndpoint: (id) {
                        if (_formVisible) _closeForm();
                        widget.onSelectEndpoint(id);
                      },
                      edit: _openEditForm,
                      remove: (item) => unawaited(_confirmRemove(item)),
                    ),
                  ),
                  const SizedBox(width: 18),
                  Expanded(
                    child: _formVisible
                        ? buildFormPane(
                            tokens,
                            isEdit: _editingEndpointId != null,
                            formProtocol: _formProtocol,
                            formError: _formError,
                            nameController: _nameController,
                            locationController: _locationController,
                            usernameController: _usernameController,
                            secretController: _secretController,
                            closeForm: _closeForm,
                            submitForm: _submitForm,
                            pickFolder: widget.onPickLocalDirectory == null ? null : _pickFolder,
                            onProtocolChanged: (protocol) => setState(() {
                              _formProtocol = protocol;
                              _formError = null;
                            }),
                          )
                        : selected == null
                        ? buildEmptyDetailPane(tokens)
                        : buildDetailPane(
                            tokens,
                            selected,
                            edit: () => _openEditForm(selected),
                            remove: () => unawaited(_confirmRemove(selected)),
                            onToggleEndpointEnabled: widget.onToggleEndpointEnabled,
                            onTestConnection: widget.onTestConnection,
                            onScanEndpoint: widget.onScanEndpoint,
                            onConfirmMissingEndpoint: widget.onConfirmMissingEndpoint,
                            onCancelScan: widget.onCancelScan,
                            onToggleLibraryView: widget.onToggleLibraryView,
                            onViewLibraryForEndpoint: widget.onViewLibraryForEndpoint,
                            onPlayPreviewSeries: widget.onPlayPreviewSeries,
                            onOpenPreviewDrawer: widget.onOpenPreviewDrawer,
                          ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
