// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'package:vela_core/vela_core.dart' show WorkspaceNavLayout;

import '../appearance_tokens_ext.dart';
import '../motion/vela_spring_motion.dart';
import '../vela_brand_mark.dart';
import '../vela_micro_widgets.dart';

import 'workspace_models.dart';
import 'workspace_sidebar.dart';
import 'workspace_transition.dart';

/// Shared shell callbacks and caption geometry for both navigation layouts.
class WorkspaceNavigationChrome extends StatelessWidget {
  const WorkspaceNavigationChrome({
    super.key,
    required this.layout,
    required this.activeTab,
    required this.brandTarget,
    required this.hideBrand,
    required this.onTabSelected,
    required this.onSearchTap,
    required this.onImportTap,
    required this.onOpenSettings,
    this.page,
    this.onHistory,
    required this.onBeginWindowDrag,
    required this.onMinimizeWindow,
    required this.onToggleMaximize,
    required this.onCloseWindow,
    required this.isMaximized,
    required this.isFullscreen,
    required this.minimalHideTopBar,
  });

  final WorkspaceNavLayout layout;
  final WorkspaceTab activeTab;
  final GlobalKey brandTarget;
  final ValueChanged<WorkspaceTab> onTabSelected;
  final VoidCallback onSearchTap, onImportTap, onOpenSettings;
  final WorkspacePage? page;
  final VoidCallback? onHistory;
  final VoidCallback onBeginWindowDrag,
      onMinimizeWindow,
      onToggleMaximize,
      onCloseWindow;
  final bool hideBrand, isMaximized, isFullscreen, minimalHideTopBar;

  @override
  Widget build(BuildContext context) {
    final sidebar = layout == WorkspaceNavLayout.sidebar;
    return Stack(
      fit: StackFit.expand,
      children: [
        if (sidebar)
          Positioned(
            top: 0,
            left: 0,
            bottom: 0,
            width: WorkspaceSidebar.barWidth,
            child: WorkspaceSidebar(
              activeTab: activeTab,
              page: page,
              onHistory: onHistory,
              brandTarget: brandTarget,
              hideBrand: hideBrand,
              onTabSelected: onTabSelected,
              onSearchTap: onSearchTap,
              onOpenSettings: onOpenSettings,
              onBeginWindowDrag: onBeginWindowDrag,
              onToggleMaximize: onToggleMaximize,
            ),
          ),
        Positioned(
          top: 0,
          left: sidebar ? WorkspaceSidebar.barWidth : 0,
          right: 0,
          child: sidebar
              ? WorkspaceWindowChromeStrip(
                  onBeginWindowDrag: onBeginWindowDrag,
                  onMinimizeWindow: onMinimizeWindow,
                  onToggleMaximize: onToggleMaximize,
                  onCloseWindow: onCloseWindow,
                  isMaximized: isMaximized,
                  isFullscreen: isFullscreen,
                )
              : WorkspaceTopBar(
                  activeTab: activeTab,
                  page: page,
                  onHistory: onHistory,
                  brandTarget: brandTarget,
                  hideBrand: hideBrand,
                  onTabSelected: onTabSelected,
                  onSearchTap: onSearchTap,
                  onImportTap: onImportTap,
                  onOpenSettings: onOpenSettings,
                  onBeginWindowDrag: onBeginWindowDrag,
                  onMinimizeWindow: onMinimizeWindow,
                  onToggleMaximize: onToggleMaximize,
                  onCloseWindow: onCloseWindow,
                  isMaximized: isMaximized,
                  isFullscreen: isFullscreen,
                  minimalHideTopBar: minimalHideTopBar,
                ),
        ),
      ],
    );
  }
}

/// The navigation capsule and the window controls share one 42 px inset.
class WorkspaceTopBar extends StatefulWidget {
  const WorkspaceTopBar({
    super.key,
    required this.activeTab,
    this.page,
    this.onHistory,
    required this.onTabSelected,
    this.onSearchTap,
    this.onImportTap,
    this.onOpenSettings,
    this.onBeginWindowDrag,
    this.onMinimizeWindow,
    this.onToggleMaximize,
    this.onCloseWindow,
    this.isMaximized = false,
    this.isFullscreen = false,
    this.showWindowControls = true,
    this.minimalHideTopBar = false,
    this.brandTarget,
    this.hideBrand = false,
  });

  static const double barHeight = 42.0;
  static const double minimalSensorHeight = 8.0;

  final WorkspaceTab activeTab;
  final ValueChanged<WorkspaceTab> onTabSelected;
  final WorkspacePage? page;
  final VoidCallback? onHistory;
  final VoidCallback? onSearchTap;
  final VoidCallback? onImportTap;
  final VoidCallback? onOpenSettings;
  final VoidCallback? onBeginWindowDrag;
  final VoidCallback? onMinimizeWindow;
  final VoidCallback? onToggleMaximize;
  final VoidCallback? onCloseWindow;
  final bool isMaximized;
  final bool isFullscreen;
  final bool showWindowControls;
  final bool minimalHideTopBar;
  final GlobalKey? brandTarget;
  final bool hideBrand;

  @override
  State<WorkspaceTopBar> createState() => _WorkspaceTopBarState();
}

class _WorkspaceTopBarState extends State<WorkspaceTopBar> {
  bool _hoveringBar = false;

  @override
  void didUpdateWidget(covariant WorkspaceTopBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.minimalHideTopBar && _hoveringBar) {
      _hoveringBar = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final barVisible = !widget.minimalHideTopBar || _hoveringBar;
    final tabs = <WorkspaceTab?>[
      WorkspaceTab.home, WorkspaceTab.discovery, WorkspaceTab.library,
      if (widget.onHistory != null) null, WorkspaceTab.sources,
    ];
    final selected = tabs.indexOf(widget.page == WorkspacePage.history ? null : widget.activeTab);
    final search = widget.page == WorkspacePage.search;
    final bar = SizedBox(
      key: const ValueKey<String>('workspace-top-bar-surface'),
      height: WorkspaceTopBar.barHeight,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth;
          final controls = widget.showWindowControls
              ? (widget.isFullscreen ? 44.0 : 132.0)
              : 0.0;
          final actions = controls + 42;
          final unit = MediaQuery.textScalerOf(context).scale(14);
          final desired = tabs.length * (unit * (tabs.length == 4 ? 3 : 4) + 30);
          final brand = width > 630
              ? 96.0
              : width > 440
              ? 46.0
              : 0.0;
          final available = (width - actions - brand - 8).clamp(0.0, width);
          final tabsWidth = (width - 2 * (actions + 54))
              .clamp(148.0, desired)
              .clamp(0.0, (available - 42).clamp(0.0, width));
          final left = ((width - tabsWidth) / 2).clamp(
            brand,
            (width - actions - tabsWidth - 44).clamp(brand, width),
          );
          final searchWidth = (width - actions - left - tabsWidth - 8).clamp(
            0.0,
            276.0,
          );
          return Stack(
            children: [
              Positioned.fill(
                child: GestureDetector(
                  key: const ValueKey<String>('workspace-top-bar-drag-area'),
                  behavior: HitTestBehavior.opaque,
                  onPanStart: (_) => widget.onBeginWindowDrag?.call(),
                  onDoubleTap: widget.onToggleMaximize,
                ),
              ),
              if (brand > 0)
                Positioned(
                  left: 10,
                  top: 6,
                  width: brand - 10,
                  child: IgnorePointer(
                    child: Row(
                      children: [
                        Opacity(
                          key: widget.brandTarget,
                          opacity: widget.hideBrand ? 0 : 1,
                          child: const VelaBrandMark(size: 24),
                        ),
                        if (brand > 46) ...[
                          const SizedBox(width: 8),
                          Flexible(
                            child: Text(
                              'Vela',
                              maxLines: 1,
                              style: TextStyle(
                                color: tokens.textPrimaryColor,
                                fontSize: 15,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              if (tabsWidth > 0)
                Positioned(
                  left: left,
                  top: 4,
                  height: 34,
                  width: tabsWidth,
                  child: Container(
                    foregroundDecoration: tokens.navigationHighlight,
                    decoration: tokens.glassRimDecoration(
                      BorderRadius.circular(18),
                    ),
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: SizedBox(
                        width: tabsWidth.clamp(tabs.length * (unit * (tabs.length == 4 ? 3 : 4) + 12), desired),
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            if (!search && selected >= 0) WorkspacePill(
                              vertical: false,
                              count: tabs.length,
                              index: selected,
                              padding: const EdgeInsets.all(3),
                              decoration: BoxDecoration(
                                color: tokens.controlActiveFillColor,
                                borderRadius: BorderRadius.circular(16),
                                border: Border.all(
                                  color: tokens.accentColor.withValues(
                                    alpha: .34,
                                  ),
                                ),
                              ),
                            ),
                            Row(
                              children: [
                                for (final tab in tabs)
                                  Expanded(
                                    child: KeyedSubtree(
                                      key: ValueKey(
                                        'workspace-tab-underline-${tab?.name ?? 'history'}',
                                      ),
                                      child: _WorkspaceTopTab(
                                        label: tab?.label ?? '观看历史',
                                        selected: !search && selected >= 0 && tabs[selected] == tab,
                                        onTap: tab == null ? widget.onHistory! : () => widget.onTabSelected(tab),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              if (searchWidth > 0)
                Positioned(
                  right: actions,
                  top: 5,
                  width: searchWidth,
                  child: _WorkspaceSearchTrigger(onTap: widget.onSearchTap, active: search),
                ),
              Positioned(
                right: 0,
                top: 0,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    VelaFocusableButton(
                      label: '设置与控制中心',
                      onActivate: widget.onOpenSettings,
                      child: ExcludeSemantics(
                        child: VelaInteractiveIconButton(
                          key: const ValueKey<String>(
                            'workspace-top-bar-settings-button',
                          ),
                          icon: Icons.settings_outlined,
                          iconSize: 18,
                          color: tokens.iconPrimaryColor,
                          rotateOnHoverDegrees: -45,
                          tooltip: '设置与控制中心',
                          tooltipPreferBelow: true,
                          enabled: widget.onOpenSettings != null,
                          onTap: widget.onOpenSettings ?? () {},
                        ),
                      ),
                    ),
                    if (widget.showWindowControls) ...<Widget>[
                      const SizedBox(width: 4),
                      if (!widget.isFullscreen) ...<Widget>[
                        WorkspaceWindowButton(
                          key: const ValueKey<String>(
                            'workspace-window-minimize',
                          ),
                          tooltip: '最小化',
                          icon: Icons.remove,
                          onTap: widget.onMinimizeWindow,
                        ),
                        WorkspaceWindowButton(
                          key: const ValueKey<String>(
                            'workspace-window-maximize',
                          ),
                          tooltip: widget.isMaximized ? '还原' : '最大化',
                          icon: widget.isMaximized
                              ? Icons.filter_none
                              : Icons.crop_square,
                          iconSize: 13,
                          onTap: widget.onToggleMaximize,
                        ),
                      ],
                      WorkspaceWindowButton(
                        key: const ValueKey<String>('workspace-window-close'),
                        tooltip: '关闭',
                        icon: Icons.close,
                        hoverColor: tokens.dangerColor,
                        onTap: widget.onCloseWindow,
                      ),
                    ],
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );

    if (!widget.minimalHideTopBar) {
      return bar;
    }

    return MouseRegion(
      key: const ValueKey<String>('workspace-top-bar-minimal-sensor'),
      onEnter: (_) => setState(() => _hoveringBar = true),
      onExit: (_) => setState(() => _hoveringBar = false),
      child: barVisible
          ? bar
          : const SizedBox(
              height: WorkspaceTopBar.minimalSensorHeight,
              width: double.infinity,
            ),
    );
  }
}

class _WorkspaceTopTab extends StatefulWidget {
  const _WorkspaceTopTab({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_WorkspaceTopTab> createState() => _WorkspaceTopTabState();
}

class _WorkspaceTopTabState extends State<_WorkspaceTopTab> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return VelaFocusableButton(
      onActivate: widget.onTap,
      selected: widget.selected,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          excludeFromSemantics: true,
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: SizedBox(
            height: WorkspaceTopBar.barHeight,
            child: Center(
              child: AnimatedDefaultTextStyle(
                duration: VelaMotionPolicy.of(context).hoverDuration,
                style: TextStyle(
                  color: widget.selected || _hovered
                      ? tokens.textPrimaryColor
                      : tokens.textSecondaryColor,
                  fontSize: 13.5,
                  fontWeight: widget.selected
                      ? FontWeight.w700
                      : FontWeight.w500,
                ),
                child: Text(widget.label, maxLines: 1, softWrap: false),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _WorkspaceSearchTrigger extends StatefulWidget {
  const _WorkspaceSearchTrigger({this.onTap, required this.active});
  final bool active;

  final VoidCallback? onTap;

  @override
  State<_WorkspaceSearchTrigger> createState() =>
      _WorkspaceSearchTriggerState();
}

class _WorkspaceSearchTriggerState extends State<_WorkspaceSearchTrigger> {
  static const _label = '搜索番剧、片源或命令';
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final button = MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        key: const ValueKey<String>('workspace-top-bar-search-trigger'),
        excludeFromSemantics: true,
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: widget.active ? tokens.accentSelectedBgColor : _hovered
                ? tokens.controlHoverFillColor
                : tokens.insetSurfaceColor.withValues(alpha: 0.9),
            borderRadius: VelaVisualTokensFlutterX.controlRadius,
            border: Border.all(
              color: _hovered
                  ? tokens.focusRingColor
                  : tokens.hairlineBorderColor,
            ),
          ),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final compact = constraints.maxWidth < 155;
              if (compact) {
                return SizedBox(
                  height: 30,
                  child: Icon(
                    Icons.search_rounded,
                    size: 16,
                    color: tokens.iconPrimaryColor,
                  ),
                );
              }
              return SizedBox(
                height: 30,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  child: Row(
                    children: <Widget>[
                      ...<Widget>[
                        Icon(
                          Icons.search_rounded,
                          size: 15,
                          color: tokens.textMutedColor,
                        ),
                        const SizedBox(width: 8),
                      ],
                      Expanded(
                        child: Text(
                          _label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: tokens.textMutedColor,
                            fontSize: 12,
                          ),
                        ),
                      ),
                      ...<Widget>[
                        const SizedBox(width: 8),
                        DecoratedBox(
                          decoration: BoxDecoration(
                            color: tokens.controlFillColor,
                            borderRadius: VelaVisualTokensFlutterX.badgeRadius,
                            border: Border.all(
                              color: tokens.hairlineBorderColor,
                            ),
                          ),
                          child: Padding(
                            padding: EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            child: Text(
                              'Ctrl+K',
                              style: TextStyle(
                                color: tokens.textSecondaryColor,
                                fontSize: 10.5,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
    return VelaFocusableButton(
      label: _label,
      selected: widget.active,
      onActivate: widget.onTap,
      child: Semantics(hint: 'Ctrl+K', excludeSemantics: true, child: button),
    );
  }
}
