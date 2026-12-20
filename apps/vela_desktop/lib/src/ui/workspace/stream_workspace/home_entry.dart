// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../appearance_tokens_ext.dart';

final class StreamHomeEntry extends StatelessWidget {
  const StreamHomeEntry({
    super.key,
    this.onOpenDiscovery,
    this.onOpenSources,
    this.showHint = false,
    this.onDismissHint,
  });

  final VoidCallback? onOpenDiscovery;
  final VoidCallback? onOpenSources;
  final bool showHint;
  final VoidCallback? onDismissHint;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final buttons = <Widget>[
      if (onOpenDiscovery != null)
        _entryButton(
          tokens: tokens,
          key: const ValueKey<String>('home-stream-discovery-entry'),
          icon: Icons.explore_outlined,
          label: '发现',
          onTap: onOpenDiscovery!,
        ),
      if (onOpenSources != null)
        _entryButton(
          tokens: tokens,
          key: const ValueKey<String>('home-stream-sources-entry'),
          icon: Icons.playlist_add_check_rounded,
          label: '播放来源设置',
          onTap: onOpenSources!,
        ),
    ];
    if (buttons.isEmpty) return const SizedBox.shrink();
    final entries = Wrap(spacing: 8, runSpacing: 6, children: buttons);
    if (!showHint) return entries;
    return Container(
      key: const ValueKey<String>('home-stream-hint'),
      padding: const EdgeInsets.fromLTRB(10, 6, 6, 6),
      decoration: BoxDecoration(
        color: tokens.surfaceColor.withValues(alpha: 0.96),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: tokens.accentColor.withValues(alpha: 0.34)),
        boxShadow: const <BoxShadow>[
          BoxShadow(
            color: Color(0x66000000),
            blurRadius: 14,
            offset: Offset(0, 4),
          ),
        ],
      ),
      child: Wrap(
        spacing: 8,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          const Text(
            '在线发现与播放来源按需配置，不预置任何仓库。',
            style: TextStyle(
              color: Colors.white70,
              fontSize: VelaTypographyTokens.caption,
            ),
          ),
          entries,
          if (onDismissHint != null)
            IconButton(
              key: const ValueKey<String>('home-stream-hint-dismiss'),
              tooltip: '关闭提示',
              onPressed: onDismissHint,
              icon: const Icon(Icons.close_rounded, size: 16),
              color: Colors.white60,
              visualDensity: VisualDensity.compact,
              constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
              padding: EdgeInsets.zero,
            ),
        ],
      ),
    );
  }

  Widget _entryButton({
    required VelaVisualTokens tokens,
    required Key key,
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) => OutlinedButton.icon(
    key: key,
    onPressed: onTap,
    icon: Icon(icon, size: 16),
    label: Text(label),
    style: OutlinedButton.styleFrom(
      foregroundColor: Colors.white,
      backgroundColor: tokens.insetSurfaceColor.withValues(alpha: 0.92),
      side: BorderSide(color: Colors.white.withValues(alpha: 0.26)),
      minimumSize: const Size(0, 36),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      textStyle: const TextStyle(
        fontSize: VelaTypographyTokens.label,
        fontWeight: FontWeight.w700,
      ),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
    ),
  );
}
