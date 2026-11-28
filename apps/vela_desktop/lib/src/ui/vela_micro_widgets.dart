import 'dart:async';
import 'dart:math' as math;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

/// Hover tooltip styled like Stage 0's uosc (dark card, thin border), built on
/// Material's [Tooltip] so the overlay is always a small intrinsic-size box.
/// The previous custom OverlayPortal implementation could paint a huge dark
/// veil over half the window on hover in some environments.
class VelaTooltip extends StatelessWidget {
  const VelaTooltip({
    super.key,
    required this.message,
    required this.child,
    this.preferBelow = false,
    this.waitDuration = const Duration(milliseconds: 400),
  });

  final String message;
  final Widget child;
  final bool preferBelow;
  final Duration waitDuration;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: message,
      preferBelow: preferBelow,
      waitDuration: waitDuration,
      decoration: BoxDecoration(
        color: const Color(0xEC14161D),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: const Color(0x36FFFFFF), width: 0.9),
      ),
      textStyle: const TextStyle(
        color: Colors.white,
        fontSize: 11.5,
        fontWeight: FontWeight.w500,
        height: 1.2,
      ),
      child: child,
    );
  }
}

/// Stage 0 (`uosc/elements/Button.lua`) icon button with:
/// - `1.13x` hover scale
/// - `-0.10` click recoil spring-back
/// - optional `-45°` hover rotation (used for settings/quality gears)
class VelaInteractiveIconButton extends StatefulWidget {
  const VelaInteractiveIconButton({
    super.key,
    required this.tooltip,
    required this.icon,
    required this.onTap,
    this.iconSize = 20,
    this.color = Colors.white,
    this.active = false,
    this.activeColor = const Color(0xFF00AEEC),
    this.rotateOnHoverDegrees = 0.0,
    this.padding = const EdgeInsets.all(6),
    this.tooltipPreferBelow = false,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback onTap;
  final double iconSize;
  final Color color;
  final bool active;
  final Color activeColor;
  final double rotateOnHoverDegrees;
  final EdgeInsetsGeometry padding;
  final bool tooltipPreferBelow;

  @override
  State<VelaInteractiveIconButton> createState() =>
      _VelaInteractiveIconButtonState();
}

class _VelaInteractiveIconButtonState extends State<VelaInteractiveIconButton> {
  bool _hovered = false;
  bool _pressed = false;
  Timer? _recoilTimer;

  @override
  void dispose() {
    _recoilTimer?.cancel();
    super.dispose();
  }

  void _triggerTap() {
    _recoilTimer?.cancel();
    setState(() => _pressed = true);
    _recoilTimer = Timer(const Duration(milliseconds: 95), () {
      if (mounted) setState(() => _pressed = false);
    });
    widget.onTap();
  }

  @override
  Widget build(BuildContext context) {
    final targetScale = _pressed ? 0.90 : (_hovered ? 1.13 : 1.0);
    final angleRad = _hovered
        ? widget.rotateOnHoverDegrees * math.pi / 180.0
        : 0.0;
    final bgColor = widget.active
        ? widget.activeColor.withValues(alpha: _hovered ? 0.26 : 0.14)
        : (_hovered ? const Color(0x14FFFFFF) : Colors.transparent);

    return VelaTooltip(
      message: widget.tooltip,
      preferBelow: widget.tooltipPreferBelow,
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
          onTap: _triggerTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            curve: Curves.easeOutCubic,
            padding: widget.padding,
            decoration: BoxDecoration(
              color: bgColor,
              borderRadius: BorderRadius.circular(8),
            ),
            child: TweenAnimationBuilder<double>(
              tween: Tween<double>(begin: 1.0, end: targetScale),
              duration: Duration(milliseconds: _pressed ? 70 : 150),
              curve: _pressed ? Curves.easeOut : Curves.easeOutBack,
              builder: (context, scale, child) {
                return Transform.scale(scale: scale, child: child);
              },
              child: TweenAnimationBuilder<double>(
                tween: Tween<double>(begin: 0.0, end: angleRad),
                duration: const Duration(milliseconds: 180),
                curve: Curves.easeOutCubic,
                builder: (context, rad, child) {
                  return Transform.rotate(angle: rad, child: child);
                },
                child: Icon(
                  widget.icon,
                  size: widget.iconSize,
                  color: widget.active ? widget.activeColor : widget.color,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Stage 0 (`uosc/elements/TextButton.lua`) pill button with hover scale,
/// click recoil, optional rotating icon, and custom tooltip.
class VelaInteractivePillButton extends StatefulWidget {
  const VelaInteractivePillButton({
    super.key,
    required this.label,
    required this.active,
    required this.accent,
    required this.onTap,
    this.tooltip,
    this.leadingIcon,
    this.rotateIconOnHoverDegrees = 0.0,
  });

  final String label;
  final bool active;
  final Color accent;
  final VoidCallback onTap;
  final String? tooltip;
  final IconData? leadingIcon;
  final double rotateIconOnHoverDegrees;

  @override
  State<VelaInteractivePillButton> createState() =>
      _VelaInteractivePillButtonState();
}

class _VelaInteractivePillButtonState extends State<VelaInteractivePillButton> {
  bool _hovered = false;
  bool _pressed = false;
  Timer? _recoilTimer;

  @override
  void dispose() {
    _recoilTimer?.cancel();
    super.dispose();
  }

  void _triggerTap() {
    _recoilTimer?.cancel();
    setState(() => _pressed = true);
    _recoilTimer = Timer(const Duration(milliseconds: 95), () {
      if (mounted) setState(() => _pressed = false);
    });
    widget.onTap();
  }

  @override
  Widget build(BuildContext context) {
    final targetScale = _pressed ? 0.94 : (_hovered ? 1.06 : 1.0);
    final angleRad = _hovered
        ? widget.rotateIconOnHoverDegrees * math.pi / 180.0
        : 0.0;
    final bgColor = widget.active
        ? widget.accent.withValues(alpha: _hovered ? 0.30 : 0.22)
        : (_hovered ? const Color(0x1AFFFFFF) : const Color(0x10FFFFFF));
    final borderColor = widget.active
        ? widget.accent.withValues(alpha: _hovered ? 0.9 : 0.7)
        : (_hovered ? const Color(0x30FFFFFF) : const Color(0x1AFFFFFF));

    final button = MouseRegion(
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
        onTap: _triggerTap,
        child: TweenAnimationBuilder<double>(
          tween: Tween<double>(begin: 1.0, end: targetScale),
          duration: Duration(milliseconds: _pressed ? 70 : 150),
          curve: _pressed ? Curves.easeOut : Curves.easeOutBack,
          builder: (context, scale, child) {
            return Transform.scale(scale: scale, child: child);
          },
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            curve: Curves.easeOutCubic,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: bgColor,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: borderColor),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                if (widget.leadingIcon != null) ...<Widget>[
                  TweenAnimationBuilder<double>(
                    tween: Tween<double>(begin: 0.0, end: angleRad),
                    duration: const Duration(milliseconds: 180),
                    curve: Curves.easeOutCubic,
                    builder: (context, rad, child) {
                      return Transform.rotate(angle: rad, child: child);
                    },
                    child: Icon(
                      widget.leadingIcon,
                      size: 13.5,
                      color: widget.active ? widget.accent : Colors.white70,
                    ),
                  ),
                  const SizedBox(width: 5),
                ],
                Text(
                  widget.label,
                  style: TextStyle(
                    color: widget.active ? widget.accent : Colors.white,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    if (widget.tooltip == null || widget.tooltip!.isEmpty) {
      return button;
    }
    return VelaTooltip(message: widget.tooltip!, child: button);
  }
}
