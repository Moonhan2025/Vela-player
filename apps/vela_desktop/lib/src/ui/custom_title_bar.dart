import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../app/vela_player_controller.dart';
import 'vela_micro_widgets.dart';

/// Custom frameless title bar matching Vela's dark anime aesthetic.
class CustomTitleBar extends StatelessWidget {
  const CustomTitleBar({
    super.key,
    required this.controller,
    required this.uiFpsListenable,
  });

  final VelaPlayerController controller;
  final ValueNotifier<double> uiFpsListenable;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 36,
      decoration: const BoxDecoration(
        color: Color(0xFF12141A),
        border: Border(bottom: BorderSide(color: Color(0x1FFFFFFF))),
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onPanStart: (_) => unawaited(controller.beginWindowDrag()),
              onDoubleTap: () => unawaited(controller.toggleMaximizeWindow()),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Row(
                  children: <Widget>[
                    Container(
                      width: 20,
                      height: 20,
                      decoration: BoxDecoration(
                        gradient: const LinearGradient(
                          colors: <Color>[Color(0xFFFB7299), Color(0xFF00AEEC)],
                        ),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: const Icon(
                        Icons.play_arrow_rounded,
                        size: 15,
                        color: Colors.white,
                      ),
                    ),
                    const SizedBox(width: 8),
                    const Text(
                      'Vela',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.4,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Flexible(
                      child: Text(
                        controller.currentItem?.displayTitle ??
                            'Plan B · Vulkan + AnimeJaNai',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white60,
                          fontSize: 12,
                        ),
                      ),
                    ),
                    if (controller.mediaVisible) ...<Widget>[
                      const SizedBox(width: 10),
                      _TitleBadge(
                        label: controller.activeSlotSpec.name,
                        accent: controller.activeSlot > 0
                            ? const Color(0xFFFB7299)
                            : const Color(0xFF00AEEC),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
          ValueListenableBuilder<double>(
            valueListenable: uiFpsListenable,
            builder: (context, fps, _) {
              return Padding(
                padding: const EdgeInsets.only(right: 6),
                child: Text(
                  '${fps.toStringAsFixed(0)} Hz',
                  style: const TextStyle(
                    color: Colors.white38,
                    fontSize: 11,
                    fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
                  ),
                ),
              );
            },
          ),
          _TitleBarAction(
            tooltip: controller.diagnosticsOpen ? '收起诊断面板' : '展开诊断面板',
            icon: Icons.analytics_outlined,
            active: controller.diagnosticsOpen,
            onTap: controller.toggleDiagnosticsDrawer,
          ),
          _TitleBarAction(
            tooltip: '最小化',
            icon: Icons.remove,
            onTap: () => unawaited(controller.minimizeWindow()),
          ),
          _TitleBarAction(
            tooltip: controller.windowState.isMaximized ? '还原' : '最大化',
            icon: controller.windowState.isMaximized
                ? Icons.filter_none
                : Icons.crop_square,
            iconSize: 13,
            onTap: () => unawaited(controller.toggleMaximizeWindow()),
          ),
          _TitleBarAction(
            tooltip: '关闭',
            icon: Icons.close,
            hoverColor: const Color(0xFFC42B1C),
            onTap: () => unawaited(controller.closeWindow()),
          ),
        ],
      ),
    );
  }
}

class _TitleBadge extends StatelessWidget {
  const _TitleBadge({required this.label, required this.accent});

  final String label;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: accent.withValues(alpha: 0.45)),
      ),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          color: accent,
          fontSize: 10.5,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

class _TitleBarAction extends StatefulWidget {
  const _TitleBarAction({
    required this.tooltip,
    required this.icon,
    required this.onTap,
    this.iconSize = 15,
    this.hoverColor = const Color(0xFF272B36),
    this.active = false,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback onTap;
  final double iconSize;
  final Color hoverColor;
  final bool active;

  @override
  State<_TitleBarAction> createState() => _TitleBarActionState();
}

class _TitleBarActionState extends State<_TitleBarAction> {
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
    final targetScale = _pressed ? 0.90 : (_hovered ? 1.10 : 1.0);
    return VelaTooltip(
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
          behavior: HitTestBehavior.opaque,
          onTapDown: (_) => setState(() => _pressed = true),
          onTapCancel: () => setState(() => _pressed = false),
          onTap: () {
            _recoilTimer?.cancel();
            setState(() => _pressed = true);
            _recoilTimer = Timer(const Duration(milliseconds: 90), () {
              if (mounted) setState(() => _pressed = false);
            });
            widget.onTap();
          },
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            curve: Curves.easeOutCubic,
            width: 44,
            height: 36,
            color: _hovered
                ? widget.hoverColor
                : (widget.active
                    ? const Color(0xFF1F2430)
                    : Colors.transparent),
            alignment: Alignment.center,
            child: TweenAnimationBuilder<double>(
              tween: Tween<double>(begin: 1.0, end: targetScale),
              duration: Duration(milliseconds: _pressed ? 70 : 140),
              curve: _pressed ? Curves.easeOut : Curves.easeOutBack,
              builder: (context, scale, child) {
                return Transform.scale(scale: scale, child: child);
              },
              child: Icon(
                widget.icon,
                size: widget.iconSize,
                color: widget.active ? const Color(0xFF00AEEC) : Colors.white70,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
