import 'package:flutter/foundation.dart' show VoidCallback;
import 'package:vela_core/vela_core.dart' show CommandPaletteEntry, CommandPaletteEntryKind;

const List<CommandPaletteEntry> streamPaletteEntries =
    <CommandPaletteEntry>[
      CommandPaletteEntry(
        id: 'stream:discovery',
        kind: CommandPaletteEntryKind.recentWatch,
        title: '发现 / 在线番剧',
        subtitle: '打开在线番剧发现与系列指南',
        keywords: <String>['发现', '在线', '番剧', 'stream', 'discover'],
      ),
      CommandPaletteEntry(
        id: 'stream:rules',
        kind: CommandPaletteEntryKind.controlCenterSection,
        title: '播放来源设置（导入规则/仓库）',
        subtitle: '导入兼容规则或 HTTPS 仓库',
        keywords: <String>[
          '播放来源',
          '规则',
          '仓库',
          'HTTPS',
          'Kazumi',
          'stream',
          'rules',
        ],
      ),
    ];

void handleStreamPaletteEntry(
  CommandPaletteEntry entry, {
  required VoidCallback openDiscoveryTab,
  required VoidCallback openOnlineSourcesSegment,
}) {
  streamPaletteAction(entry,
    openDiscoveryTab: openDiscoveryTab,
    openOnlineSourcesSegment: openOnlineSourcesSegment,
  )?.call();
}

VoidCallback? streamPaletteAction(
  CommandPaletteEntry entry, {
  required VoidCallback openDiscoveryTab,
  required VoidCallback openOnlineSourcesSegment,
}) => switch (entry.id) {
  'stream:discovery' => openDiscoveryTab,
  'stream:rules' => openOnlineSourcesSegment,
  _ => null,
};
