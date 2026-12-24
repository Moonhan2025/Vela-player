// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../appearance_tokens_ext.dart';
import '../../control_center/control_center_widgets.dart';
import '../workspace_models.dart';
import 'source_status.dart';

Widget buildLeftList(
  VelaVisualTokens tokens,
  List<WorkspaceSourceEndpointModel> localEndpoints,
  List<WorkspaceSourceEndpointModel> remoteEndpoints,
  WorkspaceSourceEndpointModel? selected, {
  required int endpointCount,
  required ValueChanged<String> selectEndpoint,
  required ValueChanged<WorkspaceSourceEndpointModel> edit,
  required ValueChanged<WorkspaceSourceEndpointModel> remove,
}) {
  return Container(
    decoration: BoxDecoration(
      color: tokens.surfaceColor,
      borderRadius: VelaVisualTokensFlutterX.cardRadius,
      border: Border.all(color: tokens.hairlineBorderColor),
    ),
    child: endpointCount == 0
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
                    '片源 $endpointCount',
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
                    onTap: () => selectEndpoint(item.endpoint.endpointId),
                    onEdit: () => edit(item),
                    onRemove: () => remove(item),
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
                    onTap: () => selectEndpoint(item.endpoint.endpointId),
                    onEdit: () => edit(item),
                    onRemove: () => remove(item),
                  ),
                  const SizedBox(height: 8),
                ],
              ],
            ],
          ),
  );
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
                protocolIcon(item.effectiveProtocol),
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
                      '${item.effectiveProtocol.shortLabel} · ${availabilityLabel(item)} · ${item.seriesCount} 部',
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
