import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../app/playback_orchestrator/index.dart'
    as playback
    show VelaToastMessage;
import '../app/danmaku_session/search_index.dart'
    as feedback
    show VelaToastKind;
import 'appearance_tokens_ext.dart';
import 'motion/vela_spring_motion.dart';

import 'package:vela_core/vela_core.dart'
    show VelaAccentPalette, VelaSpringSpec;

typedef VelaToastMessage = playback.VelaToastMessage;

/// Preserve the widget API and the exact enum used by notification callbacks.
typedef VelaToastKind = feedback.VelaToastKind;

/// Stage 0 (`uosc_danmaku/modules/render.lua`) style left-sliding translucent
/// toast card placed cleanly below the 36dp custom title bar.
class VelaLeftSlideToast extends StatefulWidget {
  const VelaLeftSlideToast({
    super.key,
    required this.toast,
    this.positionInShell = false,
    this.onExpired,
  });

  final VelaToastMessage? toast;
  final bool positionInShell;
  final ValueChanged<VelaToastMessage>? onExpired;

  @override
  State<VelaLeftSlideToast> createState() => _VelaLeftSlideToastState();
}

class _VelaLeftSlideToastState extends State<VelaLeftSlideToast>
    with SingleTickerProviderStateMixin {
  late final _anim = AnimationController.unbounded(vsync: this);
  late VelaMotionPolicy _policy;
  VelaToastMessage? _displayed;
  Timer? _hideTimer;
  bool _visible = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _policy = VelaMotionPolicy.of(context);
    if (_displayed == null && widget.toast != null) {
      _showToast(widget.toast!);
    } else if ((_policy.reduced || !_policy.allowBouncy) && _anim.isAnimating) {
      _move(_visible);
    }
  }

  @override
  void didUpdateWidget(covariant VelaLeftSlideToast oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = widget.toast;
    if (next == null && _visible) {
      _hideTimer?.cancel();
      _move(false);
    } else if (next != null && next.id != oldWidget.toast?.id) {
      _showToast(next);
    }
  }

  void _move(bool visible) {
    _visible = visible;
    final spring = _policy.microSpring;
    // Retain damping ratio while meeting the toast’s 200 ms dismissal budget.
    const rate = 3.0;
    animateWithVelaSpring(
      _anim,
      target: visible ? 1 : 0,
      spec: VelaSpringSpec(
        spring.mass,
        spring.stiffness * rate * rate,
        spring.damping * rate,
      ),
      motionDisabled: _policy.reduced,
    );
  }

  void _showToast(VelaToastMessage message) {
    _hideTimer?.cancel();
    _displayed = message;
    _move(true);
    _hideTimer = Timer(message.duration, () {
      if (mounted) _move(false);
      widget.onExpired?.call(message);
    });
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _anim.dispose();
    super.dispose();
  }

  static Color _accentColor(VelaToastKind kind, Color accent) {
    return switch (kind) {
      VelaToastKind.success => Color(VelaAccentPalette.emeraldMint.primaryArgb),
      VelaToastKind.info => accent,
      VelaToastKind.warning => Color(VelaAccentPalette.amberGold.primaryArgb),
      VelaToastKind.error => Color(VelaAccentPalette.coralOrange.primaryArgb),
    };
  }

  @override
  Widget build(BuildContext context) {
    final msg = _displayed;
    final onlineError =
        msg?.kind == VelaToastKind.error && msg?.title == '在线播放失败';
    // Use the displayed message through fade-out, even after dismissal.
    final card = msg == null
        ? const SizedBox.shrink()
        : _card(context, msg, onlineError);
    if (!widget.positionInShell) return card;
    return Positioned(
      top: onlineError ? 44 : 56,
      left: onlineError ? 112 : 18,
      right: onlineError ? 24 : null,
      child: onlineError
          ? Align(alignment: Alignment.topRight, child: card)
          : card,
    );
  }

  Widget _card(BuildContext context, VelaToastMessage msg, bool onlineError) {
    final slide = Tween<Offset>(
      begin: onlineError ? Offset.zero : const Offset(-1.12, 0.0),
      end: Offset.zero,
    ).animate(_anim);
    final tokens = VelaAppearanceScope.of(context);
    final accent = tokens.statusFg(_accentColor(msg.kind, tokens.accentColor));
    final hasAction = msg.actionLabel != null && msg.onAction != null;

    Widget actionButton(String label, VoidCallback onPressed) => TextButton(
      onPressed: () {
        if (!_visible || _anim.value <= 0 || _displayed?.id != msg.id) {
          return;
        }
        _hideTimer?.cancel();
        _move(false);
        widget.onExpired?.call(msg);
        onPressed();
      },
      style: TextButton.styleFrom(
        foregroundColor: tokens.focusRingColor,
        side: BorderSide(color: tokens.accentColor.withValues(alpha: 0.45)),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
        minimumSize: const Size(0, 28),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        textStyle: const TextStyle(fontSize: 11.5),
      ),
      child: Text(label, maxLines: 2, overflow: TextOverflow.ellipsis),
    );

    return AnimatedBuilder(
      animation: _anim,
      builder: (context, child) {
        if (!_visible && !_anim.isAnimating) return const SizedBox.shrink();
        // Timer dismissal also reverses the animation without a parent rebuild.
        // Keep the exit visual, but release input and accessibility together.
        final exiting = !_visible;
        return ExcludeFocus(
          // A held press belongs to this message, never its replacement.
          key: ValueKey((msg.id, exiting)),
          excluding: exiting,
          child: ExcludeSemantics(
            excluding: exiting,
            child: IgnorePointer(
              ignoring: exiting || (!hasAction && msg.actions.isEmpty),
              child: SlideTransition(
                position: slide,
                child: FadeTransition(
                  opacity: AlwaysStoppedAnimation(_anim.value.clamp(0.0, 1.0)),
                  child: child,
                ),
              ),
            ),
          ),
        );
      },
      child: ConstrainedBox(
        constraints: BoxConstraints(
          minWidth: 200,
          maxWidth: msg.actions.isEmpty
              ? 480
              : (MediaQuery.sizeOf(context).width - 36).clamp(200.0, 480.0),
        ),
        child: ClipRRect(
          clipBehavior: Clip.none,
          borderRadius: BorderRadius.circular(12),
          child: Container(
            clipBehavior: Clip.antiAlias,
            padding: const EdgeInsets.fromLTRB(12, 10, 16, 10),
            decoration: BoxDecoration(
              color: tokens.overlaySurfaceColor,
              borderRadius: BorderRadius.circular(12),
              border: tokens.overlayBorder,
              boxShadow: tokens.isLight ? tokens.elevatedDropShadows : null,
            ),
            child: IntrinsicHeight(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Container(
                    width: 4.5,
                    decoration: BoxDecoration(
                      color: accent,
                      borderRadius: BorderRadius.circular(99),
                    ),
                  ),
                  const SizedBox(width: 11),
                  Flexible(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          msg.title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: tokens.textPrimaryColor,
                            fontSize: 13.5,
                            fontWeight: FontWeight.w700,
                            height: 1.25,
                          ),
                        ),
                        if (msg.subtitle != null &&
                            msg.subtitle!.trim().isNotEmpty) ...<Widget>[
                          const SizedBox(height: 2),
                          Text(
                            msg.subtitle!,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: tokens.textSecondaryColor,
                              fontSize: 11.5,
                              height: 1.25,
                            ),
                          ),
                        ],
                        if (msg.actions.isNotEmpty) ...[
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: [
                              for (final action in msg.actions)
                                actionButton(action.label, action.onPressed),
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (hasAction && msg.actions.isEmpty) ...[
                    const SizedBox(width: 10),
                    Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 120),
                        child: actionButton(msg.actionLabel!, msg.onAction!),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
