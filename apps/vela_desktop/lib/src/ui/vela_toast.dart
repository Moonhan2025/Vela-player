import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../app/danmaku_session/search_index.dart' as feedback show VelaToastKind;
import 'appearance_tokens_ext.dart';

/// Preserve the widget API and the exact enum used by notification callbacks.
typedef VelaToastKind = feedback.VelaToastKind;

/// Immutable toast notification payload emitted by [VelaPlayerController].
@immutable
class VelaToastMessage {
  const VelaToastMessage({
    required this.id,
    required this.title,
    this.subtitle,
    this.kind = VelaToastKind.info,
    this.duration = const Duration(milliseconds: 2800),
    this.actionLabel,
    this.onAction,
    this.actions = const [],
  });

  final int id;
  final String title;
  final String? subtitle;
  final VelaToastKind kind;
  final Duration duration;
  final String? actionLabel;
  final VoidCallback? onAction;
  final List<({String label, VoidCallback onPressed})> actions;
}

/// Stage 0 (`uosc_danmaku/modules/render.lua`) style left-sliding translucent
/// toast card placed cleanly below the 36dp custom title bar.
class VelaLeftSlideToast extends StatefulWidget {
  const VelaLeftSlideToast({
    super.key,
    required this.toast,
    this.positionInShell = false,
  });

  final VelaToastMessage? toast;
  final bool positionInShell;

  @override
  State<VelaLeftSlideToast> createState() => _VelaLeftSlideToastState();
}

class _VelaLeftSlideToastState extends State<VelaLeftSlideToast>
    with SingleTickerProviderStateMixin {
  static const _showDuration = Duration(milliseconds: 240);
  static const _hideDuration = Duration(milliseconds: 200);

  late final AnimationController _anim = AnimationController(
    vsync: this,
    duration: _showDuration,
    reverseDuration: _hideDuration,
  );

  VelaToastMessage? _displayed;
  Timer? _hideTimer;

  @override
  void initState() {
    super.initState();
    _anim.addStatusListener(_handleAnimStatus);
    if (widget.toast != null) {
      _showToast(widget.toast!);
    }
  }

  void _handleAnimStatus(AnimationStatus status) {
    if (status == AnimationStatus.dismissed && mounted) {
      setState(() {});
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final tokens = VelaAppearanceScope.of(context);
    _anim.duration = tokens.effectiveDuration(_showDuration);
    _anim.reverseDuration = tokens.effectiveDuration(_hideDuration);
    if (tokens.reduceMotion && _anim.isAnimating) {
      _anim.value = _anim.status == AnimationStatus.reverse ? 0.0 : 1.0;
    }
  }

  @override
  void didUpdateWidget(covariant VelaLeftSlideToast oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = widget.toast;
    if (next == null) {
      if (_displayed != null) {
        _hideTimer?.cancel();
        unawaited(_anim.reverse());
      }
      return;
    }
    if (next.id != oldWidget.toast?.id) {
      _showToast(next);
    }
  }

  void _showToast(VelaToastMessage message) {
    _hideTimer?.cancel();
    setState(() => _displayed = message);
    _anim.forward(from: 0.0);
    _hideTimer = Timer(message.duration, () {
      if (!mounted) return;
      unawaited(_anim.reverse());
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
      VelaToastKind.success => const Color(0xFFA5E075),
      VelaToastKind.info => accent,
      VelaToastKind.warning => const Color(0xFFFFCA58),
      VelaToastKind.error => const Color(0xFFFF616E),
    };
  }

  @override
  Widget build(BuildContext context) {
    final msg = _displayed;
    final onlineError = msg?.kind == VelaToastKind.error && msg?.title == '在线播放失败';
    // Use the displayed message through fade-out, even after dismissal.
    final card = msg == null ? const SizedBox.shrink() : _card(context, msg, onlineError);
    if (!widget.positionInShell) return card;
    return Positioned(
      top: onlineError ? 44 : 56,
      left: onlineError ? 112 : 18,
      right: onlineError ? 24 : null,
      child: onlineError ? Align(alignment: Alignment.topRight, child: card) : card,
    );
  }

  Widget _card(BuildContext context, VelaToastMessage msg, bool onlineError) {

    final slide = Tween<Offset>(
      begin: onlineError ? Offset.zero : const Offset(-1.12, 0.0),
      end: Offset.zero,
    ).animate(
      CurvedAnimation(
        parent: _anim,
        curve: Curves.easeOutCubic,
        reverseCurve: Curves.easeInCubic,
      ),
    );
    final fade = CurvedAnimation(
      parent: _anim,
      curve: const Interval(0.0, 0.72, curve: Curves.easeOut),
      reverseCurve: Curves.easeIn,
    );

    final tokens = VelaAppearanceScope.of(context);
    final accent = _accentColor(msg.kind, tokens.accentColor);
    final hasAction = msg.actionLabel != null && msg.onAction != null;

    Widget actionButton(String label, VoidCallback onPressed) => TextButton(
      onPressed: () {
        if (_anim.status == AnimationStatus.reverse || _anim.isDismissed ||
            _displayed?.id != msg.id) {
          return;
        }
        _hideTimer?.cancel();
        unawaited(_anim.reverse());
        onPressed();
      },
      style: TextButton.styleFrom(
        foregroundColor: tokens.accentColor,
        side: BorderSide(color: tokens.accentColor.withValues(alpha: 0.45)),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
        minimumSize: const Size(0, 28),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        textStyle: const TextStyle(fontSize: 11.5),
      ),
      child: Text(label),
    );

    return IgnorePointer(
      ignoring: !hasAction && msg.actions.isEmpty,
      child: AnimatedBuilder(
        animation: _anim,
        builder: (context, child) {
          if (_anim.isDismissed) return const SizedBox.shrink();
          return SlideTransition(
            position: slide,
            child: FadeTransition(
              opacity: fade,
              child: child,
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
            borderRadius: BorderRadius.circular(12),
            child: Container(
              padding: const EdgeInsets.fromLTRB(12, 10, 16, 10),
              decoration: BoxDecoration(
                color: tokens.overlaySurfaceColor,
                borderRadius: BorderRadius.circular(12),
                border: tokens.overlayBorder,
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
                            style: const TextStyle(
                              color: Colors.white,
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
                              style: const TextStyle(
                                color: Color(0xFFDCE0E8),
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
                      Center(child: actionButton(msg.actionLabel!, msg.onAction!)),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
