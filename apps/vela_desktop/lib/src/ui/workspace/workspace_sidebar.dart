// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../appearance_tokens_ext.dart';
import '../vela_brand_mark.dart';
import '../vela_micro_widgets.dart';
import 'workspace_models.dart';
import 'workspace_transition.dart';

/// Frameless 68px narrow left sidebar navigation rail (default layout in v1.2.0).
///
/// Vertical hierarchy:
/// 1. Top: Vela Logo + pinned Search icon button (triggers Ctrl+K command palette).
/// 2. Middle: `首页` -> `发现` -> `番剧库` -> `片源` with rounded pill highlight.
/// 3. Bottom: Settings gear icon button only (no `+ 导入` button in nav chrome).
class WorkspaceSidebar extends StatelessWidget {
  const WorkspaceSidebar({
    super.key,
    required this.activeTab,
    required this.onTabSelected,
    this.onSearchTap,
    this.onOpenSettings,
    this.onBeginWindowDrag,
    this.onToggleMaximize,
    this.brandTarget,
    this.hideBrand = false,
  });

  static const double barWidth = 68.0;

  final WorkspaceTab activeTab;
  final ValueChanged<WorkspaceTab> onTabSelected;
  final VoidCallback? onSearchTap;
  final VoidCallback? onOpenSettings;
  final VoidCallback? onBeginWindowDrag;
  final VoidCallback? onToggleMaximize;
  final GlobalKey? brandTarget;
  final bool hideBrand;

  static const List<({WorkspaceTab tab, IconData icon, IconData activeIcon})>
  _navItems = <({WorkspaceTab tab, IconData icon, IconData activeIcon})>[
    (
      tab: WorkspaceTab.home,
      icon: Icons.home_outlined,
      activeIcon: Icons.home_rounded,
    ),
    (
      tab: WorkspaceTab.discovery,
      icon: Icons.explore_outlined,
      activeIcon: Icons.explore_rounded,
    ),
    (
      tab: WorkspaceTab.library,
      icon: Icons.video_library_outlined,
      activeIcon: Icons.video_library_rounded,
    ),
    (
      tab: WorkspaceTab.sources,
      icon: Icons.dns_outlined,
      activeIcon: Icons.dns_rounded,
    ),
  ];

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final railBg = tokens.oledPureBlack
        ? Colors.black
        : const Color(0xFF0A0B0E);

    return Container(
      key: const ValueKey<String>('workspace-sidebar'),
      width: barWidth,
      color: railBg,
      child: Column(
        children: <Widget>[
          // Top draggable brand header
          GestureDetector(
            key: const ValueKey<String>('workspace-sidebar-drag-area'),
            behavior: HitTestBehavior.opaque,
            onPanStart: (_) => onBeginWindowDrag?.call(),
            onDoubleTap: onToggleMaximize,
            child: Padding(
              padding: const EdgeInsets.only(top: 16, bottom: 10),
              child: Center(
                child: Opacity(
                  opacity: hideBrand ? 0 : 1,
                  child: VelaBrandMark(key: brandTarget, size: 28),
                ),
              ),
            ),
          ),
          // Pinned search button (Ctrl+K)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            child: _SidebarIconPill(
              key: const ValueKey<String>('workspace-sidebar-search'),
              icon: Icons.search_rounded,
              label: '搜索',
              active: false,
              tokens: tokens,
              onTap: onSearchTap,
            ),
          ),
          const SizedBox(height: 30),
          // Middle primary nav tabs
          Expanded(
            child: SingleChildScrollView(
              physics: const ClampingScrollPhysics(),
              child: Stack(
                children: [
                  Positioned.fill(
                    child: WorkspacePill(
                      vertical: true,
                      count: _navItems.length,
                      index: _navItems.indexWhere(
                        (item) => item.tab == activeTab,
                      ),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: tokens.accentColor.withValues(alpha: .16),
                        borderRadius: VelaVisualTokensFlutterX.cardRadius,
                        border: Border.all(
                          color: tokens.accentColor.withValues(alpha: .34),
                        ),
                      ),
                    ),
                  ),
                  Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      for (final item in _navItems)
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 3,
                          ),
                          child: _SidebarNavItem(
                            key: ValueKey<String>(
                              'workspace-sidebar-tab-${item.tab.name}',
                            ),
                            tab: item.tab,
                            icon: activeTab == item.tab
                                ? item.activeIcon
                                : item.icon,
                            active: activeTab == item.tab,
                            tokens: tokens,
                            onTap: () => onTabSelected(item.tab),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          // Bottom settings button only
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 16),
            child: VelaFocusableButton(
              label: '设置与控制中心',
              onActivate: onOpenSettings,
              child: ExcludeSemantics(
                child: VelaInteractiveIconButton(
                  key: const ValueKey<String>('workspace-sidebar-settings'),
                  icon: Icons.settings_outlined,
                  iconSize: 20,
                  color: Colors.white70,
                  rotateOnHoverDegrees: -45,
                  enabled: onOpenSettings != null,
                  onTap: onOpenSettings ?? () {},
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Minimal transparent top drag + Win11 window controls strip used when
/// [WorkspaceNavLayout.sidebar] is active so the right inset stage has zero
/// top search chrome while preserving frameless window dragging and controls.
class WorkspaceWindowChromeStrip extends StatelessWidget {
  const WorkspaceWindowChromeStrip({
    super.key,
    this.onBeginWindowDrag,
    this.onMinimizeWindow,
    this.onToggleMaximize,
    this.onCloseWindow,
    this.isMaximized = false,
    this.isFullscreen = false,
    this.showWindowControls = true,
  });

  static const double barHeight = 36.0;

  final VoidCallback? onBeginWindowDrag;
  final VoidCallback? onMinimizeWindow;
  final VoidCallback? onToggleMaximize;
  final VoidCallback? onCloseWindow;
  final bool isMaximized;
  final bool isFullscreen;
  final bool showWindowControls;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      key: const ValueKey<String>('workspace-window-chrome-strip'),
      height: barHeight,
      child: Row(
        children: <Widget>[
          Expanded(
            child: GestureDetector(
              key: const ValueKey<String>('workspace-chrome-drag-area'),
              behavior: HitTestBehavior.translucent,
              onPanStart: (_) => onBeginWindowDrag?.call(),
              onDoubleTap: onToggleMaximize,
              child: const SizedBox.expand(),
            ),
          ),
          if (showWindowControls) ...<Widget>[
            if (!isFullscreen) ...<Widget>[
              _SidebarWindowButton(
                key: const ValueKey<String>('workspace-window-minimize'),
                tooltip: '最小化',
                icon: Icons.remove,
                onTap: onMinimizeWindow,
              ),
              _SidebarWindowButton(
                key: const ValueKey<String>('workspace-window-maximize'),
                tooltip: isMaximized ? '还原' : '最大化',
                icon: isMaximized ? Icons.filter_none : Icons.crop_square,
                iconSize: 13,
                onTap: onToggleMaximize,
              ),
            ],
            _SidebarWindowButton(
              key: const ValueKey<String>('workspace-window-close'),
              tooltip: '关闭',
              icon: Icons.close,
              hoverColor: const Color(0xFFC42B1C),
              onTap: onCloseWindow,
            ),
          ],
        ],
      ),
    );
  }
}

class _SidebarNavItem extends StatefulWidget {
  const _SidebarNavItem({
    super.key,
    required this.tab,
    required this.icon,
    required this.active,
    required this.tokens,
    required this.onTap,
  });

  final WorkspaceTab tab;
  final IconData icon;
  final bool active;
  final VelaVisualTokens tokens;
  final VoidCallback onTap;

  @override
  State<_SidebarNavItem> createState() => _SidebarNavItemState();
}

class _SidebarNavItemState extends State<_SidebarNavItem> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final active = widget.active;
    final tokens = widget.tokens;
    final bgColor = active
        ? Colors.transparent
        : (_hovered
              ? Colors.white.withValues(alpha: 0.06)
              : Colors.transparent);
    final fgColor = active
        ? tokens.accentColor
        : (_hovered ? Colors.white : Colors.white.withValues(alpha: 0.62));

    return Semantics(
      label: widget.tab.label,
      button: true,
      selected: active,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: workspaceMotionDisabled(context)
                ? Duration.zero
                : tokens.effectiveDuration(const Duration(milliseconds: 140)),
            curve: Curves.easeOutCubic,
            width: 52,
            padding: const EdgeInsets.symmetric(vertical: 8),
            decoration: BoxDecoration(
              color: bgColor,
              borderRadius: VelaVisualTokensFlutterX.cardRadius,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(widget.icon, size: 20, color: fgColor),
                const SizedBox(height: 3),
                Text(
                  widget.tab.label,
                  maxLines: 1,
                  overflow: TextOverflow.clip,
                  style: TextStyle(
                    color: active ? Colors.white : fgColor,
                    fontSize: 10.5,
                    fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                    height: 1.1,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SidebarIconPill extends StatefulWidget {
  const _SidebarIconPill({
    super.key,
    required this.icon,
    required this.label,
    required this.active,
    required this.tokens,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool active;
  final VelaVisualTokens tokens;
  final VoidCallback? onTap;

  @override
  State<_SidebarIconPill> createState() => _SidebarIconPillState();
}

class _SidebarIconPillState extends State<_SidebarIconPill> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final bgColor = _hovered
        ? Colors.white.withValues(alpha: 0.06)
        : Colors.transparent;
    return Semantics(
      label: widget.label,
      button: true,
      child: MouseRegion(
        cursor: widget.onTap != null
            ? SystemMouseCursors.click
            : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: widget.tokens.effectiveDuration(
              const Duration(milliseconds: 140),
            ),
            width: 44,
            height: 38,
            decoration: BoxDecoration(
              color: bgColor,
              borderRadius: VelaVisualTokensFlutterX.cardRadius,
            ),
            alignment: Alignment.center,
            child: Icon(
              widget.icon,
              size: 18,
              color: _hovered
                  ? Colors.white
                  : Colors.white.withValues(alpha: 0.72),
            ),
          ),
        ),
      ),
    );
  }
}

class _SidebarWindowButton extends StatefulWidget {
  const _SidebarWindowButton({
    super.key,
    required this.tooltip,
    required this.icon,
    this.iconSize = 15,
    this.hoverColor,
    required this.onTap,
  });

  final String tooltip;
  final IconData icon;
  final double iconSize;
  final Color? hoverColor;
  final VoidCallback? onTap;

  @override
  State<_SidebarWindowButton> createState() => _SidebarWindowButtonState();
}

class _SidebarWindowButtonState extends State<_SidebarWindowButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final hoverBg = widget.hoverColor ?? Colors.white.withValues(alpha: 0.10);
    return Tooltip(
      message: widget.tooltip,
      waitDuration: const Duration(milliseconds: 600),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: Container(
            width: 44,
            height: WorkspaceWindowChromeStrip.barHeight,
            color: _hovered ? hoverBg : Colors.transparent,
            alignment: Alignment.center,
            child: Icon(
              widget.icon,
              size: widget.iconSize,
              color: _hovered ? Colors.white : Colors.white70,
            ),
          ),
        ),
      ),
    );
  }
}
