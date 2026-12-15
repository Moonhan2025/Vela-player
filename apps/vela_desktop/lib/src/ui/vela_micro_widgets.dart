import 'dart:async';
import 'dart:math' as math;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:vela_core/vela_core.dart' show VelaVisualTokens;

import 'appearance_tokens_ext.dart';

/// Adds desktop keyboard activation and a focus ring to a custom pointer
/// control. The child retains its existing gestures, including secondary tap.
class VelaFocusableButton extends StatelessWidget {
  const VelaFocusableButton({
    super.key,
    required this.onActivate,
    required this.child,
    this.label,
    this.selected,
    this.onFocusChange,
  });

  final VoidCallback? onActivate;
  final Widget child;
  final String? label;
  final bool? selected;
  final ValueChanged<bool>? onFocusChange;

  @override
  Widget build(BuildContext context) {
    final activate = onActivate;
    return FocusableActionDetector(
      includeFocusSemantics: false,
      enabled: activate != null,
      onFocusChange: onFocusChange,
      shortcuts: const {
        SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.numpadEnter): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
      },
      actions: {
        ActivateIntent: CallbackAction<ActivateIntent>(
          onInvoke: (_) {
            activate?.call();
            return null;
          },
        ),
      },
      child: Builder(builder: (context) {
        final focused = Focus.of(context).hasPrimaryFocus;
        return Semantics(
          container: true,
          button: true,
          focusable: activate != null,
          focused: focused,
          enabled: activate != null,
          label: label,
          selected: selected,
          onTap: activate,
          child: DecoratedBox(
            position: DecorationPosition.foreground,
            decoration: BoxDecoration(
              borderRadius: VelaVisualTokensFlutterX.controlRadius,
              border: focused ? Border.all(color: Colors.white, width: 2) : null,
            ),
            child: child,
          ),
        );
      }),
    );
  }
}

/// Hover tooltip styled like Stage 0's uosc (dark card, thin border), built on
/// the same [RawTooltip] machinery Material uses so the overlay stays a small
/// intrinsic-size box (the old hand-rolled OverlayPortal could paint a huge
/// dark veil on hover). A slower 220ms fade makes the reveal clearly visible.
class VelaTooltip extends StatelessWidget {
  const VelaTooltip({
    super.key,
    required this.message,
    required this.child,
    this.preferBelow = false,
    this.waitDuration = const Duration(milliseconds: 400),
    this.verticalOffset = 24.0,
  });

  final String message;
  final Widget child;
  final bool preferBelow;
  final Duration waitDuration;
  final double verticalOffset;

  @override
  Widget build(BuildContext context) {
    if (message.isEmpty) return child;
    return RawTooltip(
      semanticsTooltip: message,
      hoverDelay: waitDuration,
      touchDelay: const Duration(milliseconds: 1500),
      dismissDelay: const Duration(milliseconds: 100),
      triggerMode: TooltipTriggerMode.longPress,
      enableFeedback: false,
      animationStyle: const AnimationStyle(
        duration: Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
        reverseDuration: Duration(milliseconds: 120),
        reverseCurve: Curves.easeInCubic,
      ),
      positionDelegate: (TooltipPositionContext context) => positionDependentBox(
        size: context.overlaySize,
        childSize: context.tooltipSize,
        target: context.target,
        preferBelow: preferBelow,
        verticalOffset: verticalOffset,
      ),
      ignorePointer: true,
      tooltipBuilder: (BuildContext context, Animation<double> animation) {
        return FadeTransition(
          opacity: animation,
          child: Container(
            constraints: const BoxConstraints(maxWidth: 420),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            decoration: BoxDecoration(
              color: const Color(0xEC14161D),
              borderRadius: BorderRadius.circular(6),
              border: Border.all(color: const Color(0x36FFFFFF), width: 0.9),
            ),
            child: Text(
              message,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
                height: 1.2,
              ),
            ),
          ),
        );
      },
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
    required this.icon,
    required this.onTap,
    this.tooltip,
    this.iconSize = 20,
    this.color = Colors.white,
    this.active = false,
    this.activeColor,
    this.rotateOnHoverDegrees = 0.0,
    this.padding = const EdgeInsets.all(6),
    this.tooltipPreferBelow = false,
    this.onHoverChanged,
    this.enabled = true,
  });

  final String? tooltip;
  final IconData icon;
  final VoidCallback onTap;
  final double iconSize;
  final Color color;
  final bool active;
  final Color? activeColor;
  final double rotateOnHoverDegrees;
  final EdgeInsetsGeometry padding;
  final bool tooltipPreferBelow;
  final ValueChanged<bool>? onHoverChanged;
  final bool enabled;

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
    final appearance = VelaAppearanceScope.of(context);
    final reduceMotion = appearance.reduceMotion;
    final activeColor = widget.activeColor ?? appearance.accentColor;
    final targetScale = !widget.enabled
        ? 1.0
        : (_pressed ? 0.90 : (_hovered ? 1.13 : 1.0));
    final angleRad = widget.enabled && _hovered
        ? widget.rotateOnHoverDegrees * math.pi / 180.0
        : 0.0;
    final bgColor = !widget.enabled
        ? Colors.transparent
        : widget.active
            ? activeColor.withValues(alpha: _hovered ? 0.26 : 0.14)
            : (_hovered ? const Color(0x14FFFFFF) : Colors.transparent);
    final icon = Icon(
      widget.icon,
      size: widget.iconSize,
      color: widget.active ? activeColor : widget.color,
    );

    final button = MouseRegion(
      cursor: widget.enabled
          ? SystemMouseCursors.click
          : SystemMouseCursors.basic,
      onEnter: (_) {
        if (!widget.enabled) return;
        setState(() => _hovered = true);
        widget.onHoverChanged?.call(true);
      },
      onExit: (_) {
        if (!widget.enabled) return;
        setState(() {
          _hovered = false;
          _pressed = false;
        });
        widget.onHoverChanged?.call(false);
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: widget.enabled && !reduceMotion
            ? (_) => setState(() => _pressed = true)
            : null,
        onTapCancel: widget.enabled && !reduceMotion
            ? () => setState(() => _pressed = false)
            : null,
        onTap: widget.enabled ? (reduceMotion ? widget.onTap : _triggerTap) : null,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          curve: Curves.easeOutCubic,
          padding: widget.padding,
          decoration: BoxDecoration(
            color: bgColor,
            borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
          ),
          child: reduceMotion ? icon : TweenAnimationBuilder<double>(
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
              child: icon,
            ),
          ),
        ),
      ),
    );

    final tooltip = widget.tooltip;
    if (tooltip == null || tooltip.isEmpty) {
      return button;
    }
    return VelaTooltip(
      message: tooltip,
      preferBelow: widget.tooltipPreferBelow,
      child: button,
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
    final reduceMotion = VelaAppearanceScope.of(context).reduceMotion;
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
    final icon = Icon(
      widget.leadingIcon,
      size: 13.5,
      color: widget.active ? widget.accent : Colors.white70,
    );
    final pill = AnimatedContainer(
      duration: const Duration(milliseconds: 140),
      curve: Curves.easeOutCubic,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
        border: Border.all(color: borderColor),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (widget.leadingIcon != null) ...<Widget>[
            if (reduceMotion)
              icon
            else
              TweenAnimationBuilder<double>(
                tween: Tween<double>(begin: 0.0, end: angleRad),
                duration: const Duration(milliseconds: 180),
                curve: Curves.easeOutCubic,
                builder: (context, rad, child) {
                  return Transform.rotate(angle: rad, child: child);
                },
                child: icon,
              ),
            const SizedBox(width: 5),
          ],
          Text(
            widget.label,
            style: TextStyle(
              color: widget.active ? widget.accent : Colors.white,
              fontSize: 13,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );

    final button = MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() {
        _hovered = false;
        _pressed = false;
      }),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: reduceMotion ? null : (_) => setState(() => _pressed = true),
        onTapCancel: reduceMotion ? null : () => setState(() => _pressed = false),
        onTap: reduceMotion ? widget.onTap : _triggerTap,
        child: reduceMotion ? pill : TweenAnimationBuilder<double>(
          tween: Tween<double>(begin: 1.0, end: targetScale),
          duration: Duration(milliseconds: _pressed ? 70 : 150),
          curve: _pressed ? Curves.easeOut : Curves.easeOutBack,
          builder: (context, scale, child) {
            return Transform.scale(scale: scale, child: child);
          },
          child: pill,
        ),
      ),
    );

    if (widget.tooltip == null || widget.tooltip!.isEmpty) {
      return button;
    }
    return VelaTooltip(message: widget.tooltip!, child: button);
  }
}
