import 'dart:math' as math;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:vela_core/vela_core.dart' show VelaVisualTokens;

import 'appearance_tokens_ext.dart';
import 'motion/vela_spring_motion.dart';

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
      // Consume repeats locally so held keys cannot retrigger or reach playback.
      shortcuts: const {
        SingleActivator(LogicalKeyboardKey.enter, includeRepeats: false):
            ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.enter): DoNothingIntent(),
        SingleActivator(LogicalKeyboardKey.numpadEnter, includeRepeats: false):
            ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.numpadEnter): DoNothingIntent(),
        SingleActivator(LogicalKeyboardKey.space, includeRepeats: false):
            ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.space): DoNothingIntent(),
      },
      actions: {
        ActivateIntent: CallbackAction<ActivateIntent>(
          onInvoke: (_) {
            activate?.call();
            return null;
          },
        ),
      },
      child: Builder(
        builder: (context) {
          final focused = Focus.of(context).hasPrimaryFocus;
          final ring = VelaAppearanceScope.of(context).focusRingColor;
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
                border: focused ? Border.all(color: ring, width: 2) : null,
                boxShadow: focused
                    ? [
                        BoxShadow(
                          color: ring.withValues(alpha: .14),
                          blurRadius: 6,
                        ),
                      ]
                    : null,
              ),
              child: child,
            ),
          );
        },
      ),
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
    final tokens = VelaAppearanceScope.of(context);
    return RawTooltip(
      semanticsTooltip: message,
      hoverDelay: waitDuration,
      touchDelay: const Duration(milliseconds: 1500),
      dismissDelay: const Duration(milliseconds: 100),
      triggerMode: TooltipTriggerMode.longPress,
      enableFeedback: false,
      animationStyle: VelaMotionPolicy.of(context).reduced
          ? AnimationStyle.noAnimation
          : const AnimationStyle(
              duration: Duration(milliseconds: 220),
              curve: Curves.easeOutCubic,
              reverseDuration: Duration(milliseconds: 120),
              reverseCurve: Curves.easeInCubic,
            ),
      positionDelegate: (TooltipPositionContext context) =>
          positionDependentBox(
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
              color: tokens.overlaySurfaceColor,
              borderRadius: BorderRadius.circular(6),
              border: tokens.overlayBorder,
            ),
            child: Text(
              message,
              style: TextStyle(
                color: tokens.textPrimaryColor,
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
    this._color,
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
  final Color? _color;
  Color get color => _color ?? VelaVisualTokensFlutterX.glint;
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

  @override
  Widget build(BuildContext context) {
    final appearance = VelaAppearanceScope.of(context);
    final reduceMotion = VelaMotionPolicy.of(context).reduced;
    final activeColor = widget.activeColor ??
        (appearance.isLight ? appearance.accentTextColor : appearance.accentColor);
    final targetScale = !widget.enabled ? 1.0 : (_hovered ? 1.13 : 1.0);
    final angleRad = widget.enabled && _hovered
        ? widget.rotateOnHoverDegrees * math.pi / 180.0
        : 0.0;
    final bgColor = !widget.enabled
        ? appearance.controlFillColor.withAlpha(0)
        : widget.active
        ? activeColor.withValues(alpha: _hovered ? 0.26 : 0.14)
        : (_hovered
              ? appearance.controlHoverFillColor
              : appearance.controlFillColor.withAlpha(0));
    final icon = Icon(
      widget.icon,
      size: widget.iconSize,
      color: !widget.enabled
          ? appearance.textDisabledColor
          : widget.active
          ? activeColor
          : widget._color ?? appearance.iconPrimaryColor,
    );

    final content = AnimatedContainer(
      duration: reduceMotion
          ? Duration.zero
          : const Duration(milliseconds: 140),
      curve: Curves.easeOutCubic,
      padding: widget.padding,
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
      ),
      child: reduceMotion
          ? icon
          : TweenAnimationBuilder<double>(
              tween: Tween<double>(begin: 1.0, end: targetScale),
              duration: const Duration(milliseconds: 150),
              curve: Curves.easeOutBack,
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
        if (!_hovered) return;
        setState(() => _hovered = false);
        widget.onHoverChanged?.call(false);
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.enabled ? widget.onTap : null,
        child: reduceMotion
            ? content
            : VelaTactilePress(
                enabled: widget.enabled,
                enableHoverLift: false,
                pressedScale: .9,
                child: content,
              ),
      ),
    );

    final tooltip = widget.tooltip;
    final target = tooltip == null || tooltip.isEmpty
        ? button
        : VelaTooltip(
            message: tooltip,
            preferBelow: widget.tooltipPreferBelow,
            child: button,
          );
    // Settings already has a labelled keyboard target in the top bar/sidebar.
    if (context.findAncestorWidgetOfExactType<VelaFocusableButton>() != null) {
      return target;
    }
    return VelaFocusableButton(
      onActivate: widget.enabled ? widget.onTap : null,
      selected: widget.active,
      child: target,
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

  @override
  Widget build(BuildContext context) {
    final appearance = VelaAppearanceScope.of(context);
    final reduceMotion = VelaMotionPolicy.of(context).reduced;
    final targetScale = _hovered ? 1.06 : 1.0;
    final angleRad = _hovered
        ? widget.rotateIconOnHoverDegrees * math.pi / 180.0
        : 0.0;
    final isLight = appearance.isLight;
    final badge = widget.active && isLight
        ? appearance.statusColors(widget.accent)
        : null;
    final bgColor = widget.active
        ? badge?.bg ?? widget.accent.withValues(alpha: _hovered ? 0.30 : 0.22)
        : (_hovered
              ? appearance.controlHoverFillColor
              : appearance.controlFillColor);
    final borderColor = widget.active
        ? badge?.border ?? widget.accent.withValues(alpha: _hovered ? 0.9 : 0.7)
        : (isLight
              ? (_hovered
                    ? appearance.hairlineBorderColor
                    : appearance.surfaceColor.withAlpha(0))
              : (_hovered
                    ? appearance.textMutedColor
                    : appearance.hairlineBorderColor));
    final activeFg = badge?.fg ?? appearance.statusFg(widget.accent);
    final icon = Icon(
      widget.leadingIcon,
      size: 13.5,
      color: widget.active
          ? activeFg
          : isLight ? appearance.iconPrimaryColor : appearance.iconSecondaryColor,
    );
    final pill = AnimatedContainer(
      duration: reduceMotion
          ? Duration.zero
          : const Duration(milliseconds: 140),
      curve: Curves.easeOutCubic,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
        border: isLight && !widget.active && !_hovered
            ? null
            : Border.all(color: borderColor),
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
          Flexible(
            child: Text(
              widget.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: widget.active
                    ? activeFg
                    : appearance.textPrimaryColor,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );

    final button = MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: reduceMotion
            ? pill
            : VelaTactilePress(
                enableHoverLift: false,
                pressedScale: .94,
                child: TweenAnimationBuilder<double>(
                  tween: Tween<double>(begin: 1.0, end: targetScale),
                  duration: const Duration(milliseconds: 150),
                  curve: Curves.easeOutBack,
                  builder: (context, scale, child) {
                    return Transform.scale(scale: scale, child: child);
                  },
                  child: pill,
                ),
              ),
      ),
    );

    final target = VelaFocusableButton(
      onActivate: widget.onTap,
      selected: widget.active,
      child: button,
    );
    if (widget.tooltip == null || widget.tooltip!.isEmpty) {
      return target;
    }
    return VelaTooltip(message: widget.tooltip!, child: target);
  }
}

/// Only duplicate a label on hover if its full value is otherwise clipped.
/// Long calendar snapshots stay in the notice rather than covering the shelf.
class VelaOverflowText extends StatelessWidget {
  const VelaOverflowText(this.data, {super.key, required this.style, this.maxLines = 1, this.scroll = false});
  final String data;
  final TextStyle style;
  final int maxLines;
  final bool scroll;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, bounds) {
      final label = Text(data, style: style, maxLines: maxLines, overflow: TextOverflow.ellipsis);
      if (data.isEmpty || !bounds.hasBoundedWidth) return label;
      final resolved = DefaultTextStyle.of(context).style.merge(style);
      final bold = MediaQuery.boldTextOf(context);
      final measure = TextPainter(
        text: TextSpan(text: data, style: bold ? resolved.copyWith(fontWeight: FontWeight.bold) : resolved),
        textDirection: Directionality.of(context),
        locale: Localizations.maybeLocaleOf(context),
        textScaler: MediaQuery.textScalerOf(context),
        maxLines: maxLines, ellipsis: '…',
      )..layout(maxWidth: bounds.maxWidth);
      final clipped = measure.didExceedMaxLines;
      final height = measure.height;
      measure.dispose();
      if (!clipped) return label;
      if (!scroll) return VelaTooltip(message: data, child: label);
      return SizedBox(height: height,
          child: SingleChildScrollView(primary: false, child: Text(data, style: style)));
    },
  );
}
