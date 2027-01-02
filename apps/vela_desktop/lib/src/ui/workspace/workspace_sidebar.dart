// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../appearance_tokens_ext.dart';
import '../motion/vela_spring_motion.dart';
import '../vela_brand_mark.dart';
import '../vela_micro_widgets.dart';
import 'workspace_models.dart';
import 'workspace_transition.dart';

/// Frameless 68px narrow left sidebar navigation rail (default layout in v1.2.0).
///
/// Vertical hierarchy:
/// 1. Top: Vela Logo + pinned Search icon button.
/// 2. Middle: the four start destinations and optional watch history.
/// 3. Bottom: Settings gear icon button only (no `+ 导入` button in nav chrome).
class WorkspaceSidebar extends StatelessWidget {
  const WorkspaceSidebar({
    super.key,
    required this.activeTab,
    required this.onTabSelected,
    this.onSearchTap,
    this.page,
    this.onHistory,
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
  final WorkspacePage? page;
  final VoidCallback? onHistory;
  final VoidCallback? onOpenSettings;
  final VoidCallback? onBeginWindowDrag;
  final VoidCallback? onToggleMaximize;
  final GlobalKey? brandTarget;
  final bool hideBrand;

  static const _navItems = <({WorkspaceTab? tab, IconData icon, IconData activeIcon})>[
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
    (tab: null, icon: Icons.history_outlined, activeIcon: Icons.history_rounded),
    (
      tab: WorkspaceTab.sources,
      icon: Icons.dns_outlined,
      activeIcon: Icons.dns_rounded,
    ),
  ];

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final items = _navItems.where((item) => item.tab != null || onHistory != null).toList();
    final search = page == WorkspacePage.search;
    final selected = items.indexWhere((item) =>
        page == WorkspacePage.history ? item.tab == null : item.tab == activeTab);
    return SizedBox(
      key: const ValueKey<String>('workspace-sidebar'),
      width: barWidth,
      child: Container(
        foregroundDecoration: tokens.navigationHighlight,
        margin: const EdgeInsets.fromLTRB(10, 10, 0, 10),
        decoration: tokens.glassRimDecoration(BorderRadius.circular(18)).copyWith(
          color: tokens.isLight ? tokens.insetSurfaceColor : null,
        ),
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
                active: search,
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
                    if (!search && selected >= 0) Positioned.fill(
                      child: WorkspacePill(
                        vertical: true,
                        count: items.length,
                        index: selected,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: tokens.isLight
                              ? tokens.accentSelectedBgColor
                              : tokens.controlActiveFillColor,
                          borderRadius: VelaVisualTokensFlutterX.cardRadius,
                          border: tokens.isLight
                              ? null
                              : Border.all(
                                  color: tokens.accentColor.withValues(alpha: .34),
                                ),
                        ),
                      ),
                    ),
                    Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        for (final item in items)
                          Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 3,
                            ),
                            child: _SidebarNavItem(
                              key: ValueKey<String>(
                                'workspace-sidebar-tab-${item.tab?.name ?? 'history'}',
                              ),
                              label: item.tab?.label ?? '观看历史',
                              icon: !search && selected >= 0 && item == items[selected]
                                  ? item.activeIcon : item.icon,
                              active: !search && selected >= 0 && item == items[selected],
                              tokens: tokens,
                              onTap: item.tab == null ? onHistory! : () => onTabSelected(item.tab!),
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
                    color: tokens.iconSecondaryColor,
                    rotateOnHoverDegrees: -45,
                    enabled: onOpenSettings != null,
                    onTap: onOpenSettings ?? () {},
                  ),
                ),
              ),
            ),
          ],
        ),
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

  static const double barHeight = 42.0;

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
        crossAxisAlignment: CrossAxisAlignment.start,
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
              WorkspaceWindowButton(
                key: const ValueKey<String>('workspace-window-minimize'),
                tooltip: '最小化',
                icon: Icons.remove,
                onTap: onMinimizeWindow,
              ),
              WorkspaceWindowButton(
                key: const ValueKey<String>('workspace-window-maximize'),
                tooltip: isMaximized ? '还原' : '最大化',
                icon: isMaximized ? Icons.filter_none : Icons.crop_square,
                iconSize: 13,
                onTap: onToggleMaximize,
              ),
            ],
            WorkspaceWindowButton(
              key: const ValueKey<String>('workspace-window-close'),
              tooltip: '关闭',
              icon: Icons.close,
              hoverColor: VelaAppearanceScope.of(context).dangerColor,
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
    required this.label,
    required this.icon,
    required this.active,
    required this.tokens,
    required this.onTap,
  });

  final String label;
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
        : (_hovered ? tokens.controlHoverFillColor : Colors.transparent);
    final fgColor = active
        ? (tokens.isLight
              ? tokens.accentTextColor
              : tokens.statusFg(tokens.accentColor))
        : (_hovered ? tokens.iconPrimaryColor : tokens.iconSecondaryColor);

    return VelaFocusableButton(
      label: widget.label,
      onActivate: widget.onTap,
      selected: active,
      child: ExcludeSemantics(child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: VelaMotionPolicy.of(context).hoverDuration,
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
                  widget.label,
                  maxLines: 1,
                  overflow: TextOverflow.clip,
                  style: TextStyle(
                    color: active
                        ? (tokens.isLight
                              ? tokens.accentTextColor
                              : tokens.textPrimaryColor)
                        : fgColor,
                    fontSize: 10.5,
                    fontWeight: active
                        ? (tokens.isLight ? FontWeight.w600 : FontWeight.w700)
                        : FontWeight.w500,
                    height: 1.1,
                  ),
                ),
              ],
            ),
          ),
        ),
      )),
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
    final bgColor = widget.active ? widget.tokens.accentSelectedBgColor
        : _hovered ? widget.tokens.controlHoverFillColor : Colors.transparent;
    return VelaFocusableButton(
      label: widget.label,
      selected: widget.active,
      onActivate: widget.onTap,
      child: MouseRegion(
        cursor: widget.onTap != null
            ? SystemMouseCursors.click
            : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          excludeFromSemantics: true,
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: VelaMotionPolicy.of(context).hoverDuration,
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
              color: _hovered || widget.active
                  ? widget.tokens.iconPrimaryColor
                  : widget.tokens.iconSecondaryColor,
            ),
          ),
        ),
      ),
    );
  }
}

class WorkspaceWindowButton extends StatefulWidget {
  const WorkspaceWindowButton({
    super.key,
    required this.tooltip,
    required this.icon,
    required this.onTap,
    this.iconSize = 16,
    this.hoverColor,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback? onTap;
  final double iconSize;
  final Color? hoverColor;

  @override
  State<WorkspaceWindowButton> createState() => _WorkspaceWindowButtonState();
}

class _WorkspaceWindowButtonState extends State<WorkspaceWindowButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final button = VelaTooltip(
      message: widget.tooltip,
      preferBelow: true,
      waitDuration: const Duration(milliseconds: 400),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          excludeFromSemantics: true,
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: VelaTactilePress(
            enabled: widget.onTap != null,
            enableHoverLift: false,
            child: Container(
              width: 44,
              height: 32,
              color: _hovered
                  ? widget.hoverColor ?? tokens.controlHoverFillColor
                  : Colors.transparent,
              alignment: Alignment.center,
              child: Icon(
                widget.icon,
                size: widget.iconSize,
                color: _hovered && widget.hoverColor != null
                    ? tokens.playbackForeground
                    : tokens.textPrimaryColor,
              ),
            ),
          ),
        ),
      ),
    );
    return VelaFocusableButton(
      label: widget.tooltip,
      onActivate: widget.onTap,
      child: ExcludeSemantics(child: button),
    );
  }
}
