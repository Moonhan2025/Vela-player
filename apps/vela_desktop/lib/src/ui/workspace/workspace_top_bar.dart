import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../appearance_tokens_ext.dart';
import '../vela_brand_mark.dart';
import '../vela_micro_widgets.dart';
import 'workspace_models.dart';

/// Frameless 48px workspace top bar: brand mark, 4 navigation tabs
/// (`首页` / `发现` / `番剧库` / `片源`), draggable blank area + Ctrl+K search trigger,
/// cold-grey outlined `+ 导入`, settings gear, and Win11 linear window controls.
class WorkspaceTopBar extends StatefulWidget {
  const WorkspaceTopBar({
    super.key,
    required this.activeTab,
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

  static const double barHeight = 48.0;
  static const double minimalSensorHeight = 8.0;

  final WorkspaceTab activeTab;
  final ValueChanged<WorkspaceTab> onTabSelected;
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
    final reduced =
        tokens.reduceMotion || MediaQuery.disableAnimationsOf(context);
    final unit = MediaQuery.textScalerOf(context).scale(14);
    double width(WorkspaceTab tab) => unit * tab.label.length;
    final left = WorkspaceTab.values
        .take(widget.activeTab.index)
        .fold<double>(14, (x, tab) => x + width(tab) + 32);

    final bar = DecoratedBox(
      key: const ValueKey<String>('workspace-top-bar-surface'),
      decoration: BoxDecoration(
        color: tokens.surfaceColor.withValues(alpha: 0.92),
        border: Border(bottom: BorderSide(color: tokens.hairlineBorderColor)),
      ),
      child: SizedBox(
        height: WorkspaceTopBar.barHeight,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final tabsNaturalWidth = WorkspaceTab.values.fold<double>(
              0,
              (sum, tab) => sum + width(tab) + 32,
            );
            final maxTabsWidth = (constraints.maxWidth - 420)
                .clamp(96.0, tabsNaturalWidth)
                .toDouble();
            return Row(
              children: <Widget>[
                const SizedBox(width: 16),
                Opacity(
                  key: widget.brandTarget,
                  opacity: widget.hideBrand ? 0 : 1,
                  child: const VelaBrandMark(size: 24),
                ),
                const SizedBox(width: 10),
                const Text(
                  'Vela',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.2,
                  ),
                ),
                const SizedBox(width: 24),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: maxTabsWidth),
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Stack(
                      children: [
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            for (final tab in WorkspaceTab.values) ...[
                              SizedBox(
                                width: width(tab) + 28,
                                child: _WorkspaceTopTab(
                                  tab: tab,
                                  selected: widget.activeTab == tab,
                                  onTap: () => widget.onTabSelected(tab),
                                ),
                              ),
                              const SizedBox(width: 4),
                            ],
                          ],
                        ),
                        AnimatedPositioned(
                          duration: Duration(milliseconds: reduced ? 0 : 240),
                          curve: Curves.easeOutCubic,
                          left: left,
                          bottom: 0,
                          width: width(widget.activeTab),
                          height: 2,
                          child: IgnorePointer(
                            child: DecoratedBox(
                              key: ValueKey(
                                'workspace-tab-underline-${widget.activeTab.name}',
                              ),
                              decoration: BoxDecoration(
                                color: tokens.accentColor,
                                borderRadius: const BorderRadius.vertical(
                                  top: Radius.circular(2),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                Expanded(
                  child: Stack(
                    alignment: Alignment.center,
                    children: <Widget>[
                      Positioned.fill(
                        child: GestureDetector(
                          key: const ValueKey<String>(
                            'workspace-top-bar-drag-area',
                          ),
                          behavior: HitTestBehavior.opaque,
                          onPanStart: (_) => widget.onBeginWindowDrag?.call(),
                          onDoubleTap: widget.onToggleMaximize,
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 320),
                          child: _WorkspaceSearchTrigger(
                            onTap: widget.onSearchTap,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 4),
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
                      color: Colors.white70,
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
                    _Win11WindowButton(
                      key: const ValueKey<String>('workspace-window-minimize'),
                      tooltip: '最小化',
                      icon: Icons.remove,
                      onTap: widget.onMinimizeWindow,
                    ),
                    _Win11WindowButton(
                      key: const ValueKey<String>('workspace-window-maximize'),
                      tooltip: widget.isMaximized ? '还原' : '最大化',
                      icon: widget.isMaximized
                          ? Icons.filter_none
                          : Icons.crop_square,
                      iconSize: 13,
                      onTap: widget.onToggleMaximize,
                    ),
                  ],
                  _Win11WindowButton(
                    key: const ValueKey<String>('workspace-window-close'),
                    tooltip: '关闭',
                    icon: Icons.close,
                    hoverColor: const Color(0xFFC42B1C),
                    onTap: widget.onCloseWindow,
                  ),
                ],
              ],
            );
          },
        ),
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
    required this.tab,
    required this.selected,
    required this.onTap,
  });

  final WorkspaceTab tab;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_WorkspaceTopTab> createState() => _WorkspaceTopTabState();
}

class _WorkspaceTopTabState extends State<_WorkspaceTopTab> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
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
                duration: Duration(
                  milliseconds:
                      VelaAppearanceScope.of(context).reduceMotion ||
                          MediaQuery.disableAnimationsOf(context)
                      ? 0
                      : 160,
                ),
                style: TextStyle(
                  color: widget.selected || _hovered
                      ? Colors.white
                      : Colors.white60,
                  fontSize: 13.5,
                  fontWeight: widget.selected
                      ? FontWeight.w700
                      : FontWeight.w500,
                ),
                child: Text(widget.tab.label, maxLines: 1, softWrap: false),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _WorkspaceSearchTrigger extends StatefulWidget {
  const _WorkspaceSearchTrigger({this.onTap});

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
            color: _hovered
                ? Colors.white.withValues(alpha: 0.08)
                : tokens.insetSurfaceColor.withValues(alpha: 0.9),
            borderRadius: VelaVisualTokensFlutterX.controlRadius,
            border: Border.all(
              color: _hovered
                  ? const Color(0x36FFFFFF)
                  : tokens.hairlineBorderColor,
            ),
          ),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final compact = constraints.maxWidth < 110;
              return SizedBox(
                height: 30,
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: compact ? 8 : 10),
                  child: Row(
                    children: <Widget>[
                      if (!compact) ...<Widget>[
                        const Icon(
                          Icons.search_rounded,
                          size: 15,
                          color: Colors.white54,
                        ),
                        const SizedBox(width: 8),
                      ],
                      const Expanded(
                        child: Text(
                          _label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: Colors.white54, fontSize: 12),
                        ),
                      ),
                      if (!compact) ...<Widget>[
                        const SizedBox(width: 8),
                        DecoratedBox(
                          decoration: BoxDecoration(
                            color: const Color(0x14FFFFFF),
                            borderRadius: VelaVisualTokensFlutterX.badgeRadius,
                            border: Border.all(color: const Color(0x22FFFFFF)),
                          ),
                          child: const Padding(
                            padding: EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            child: Text(
                              'Ctrl+K',
                              style: TextStyle(
                                color: Colors.white60,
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
      onActivate: widget.onTap,
      child: Semantics(hint: 'Ctrl+K', excludeSemantics: true, child: button),
    );
  }
}


class _Win11WindowButton extends StatefulWidget {
  const _Win11WindowButton({
    super.key,
    required this.tooltip,
    required this.icon,
    required this.onTap,
    this.iconSize = 16,
    this.hoverColor = const Color(0x1AFFFFFF),
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback? onTap;
  final double iconSize;
  final Color hoverColor;

  @override
  State<_Win11WindowButton> createState() => _Win11WindowButtonState();
}

class _Win11WindowButtonState extends State<_Win11WindowButton> {
  bool _hovered = false;
  bool _pressed = false;
  Timer? _recoilTimer;

  @override
  void dispose() {
    _recoilTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scale = _pressed ? 0.90 : (_hovered ? 1.08 : 1.0);
    final button = VelaTooltip(
      message: widget.tooltip,
      preferBelow: true,
      waitDuration: const Duration(milliseconds: 400),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() {
          _hovered = false;
          _pressed = false;
        }),
        child: GestureDetector(
          excludeFromSemantics: true,
          behavior: HitTestBehavior.opaque,
          onTapDown: (_) => setState(() => _pressed = true),
          onTapCancel: () => setState(() => _pressed = false),
          onTap: () {
            _recoilTimer?.cancel();
            setState(() => _pressed = true);
            _recoilTimer = Timer(const Duration(milliseconds: 90), () {
              if (mounted) setState(() => _pressed = false);
            });
            widget.onTap?.call();
          },
          child: Container(
            width: 44,
            height: WorkspaceTopBar.barHeight,
            color: _hovered ? widget.hoverColor : Colors.transparent,
            alignment: Alignment.center,
            child: Transform.scale(
              scale: scale,
              child: Icon(
                widget.icon,
                size: widget.iconSize,
                color: Colors.white70,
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
