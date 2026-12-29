import 'dart:ui' as ui;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart';

import 'appearance_tokens_ext.dart';

/// Formats a danmaku timeline timestamp as `MM:SS` or `H:MM:SS`.
String formatDanmakuInlineTimestamp(Duration timestamp) {
  if (timestamp <= Duration.zero) return '00:00';
  final totalSec = timestamp.inSeconds;
  final hours = totalSec ~/ 3600;
  final minutes = (totalSec % 3600) ~/ 60;
  final seconds = totalSec % 60;
  if (hours > 0) {
    return '$hours:${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
  }
  return '${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
}

/// Non-blurred rounded action bar anchored to an inline-selected danmaku.
///
/// Uses pure widget primitives (no `BackdropFilter`, no `Material` ancestor
/// required) with `VelaVisualTokens.radiusControl` (`8px`) styling.
class DanmakuInlineActionBar extends StatelessWidget {
  const DanmakuInlineActionBar({
    super.key,
    required this.timestamp,
    required this.onBlockKeyword,
    required this.onBlockSimilar,
    required this.onCopy,
    this.sourceLabel,
  });

  final Duration timestamp;
  final String? sourceLabel;
  final VoidCallback onBlockKeyword;
  final VoidCallback onBlockSimilar;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) => VelaDarkroomOverride(
    active: true,
    child: Builder(builder: _buildBar),
  );

  Widget _buildBar(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final trimmedSource = sourceLabel?.trim();
    final hasCredibleSource = trimmedSource != null && trimmedSource.isNotEmpty;
    final formattedTime = formatDanmakuInlineTimestamp(timestamp);

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {},
      child: DefaultTextStyle(
        style: TextStyle(
          color: tokens.textPrimaryColor,
          fontSize: VelaVisualTokens.fontSizeLabel,
          fontWeight: FontWeight.w500,
          height: 1.2,
          decoration: TextDecoration.none,
        ),
        child: Container(
          key: const ValueKey<String>('danmaku-inline-action-bar'),
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
          decoration: BoxDecoration(
            color: tokens.overlaySurfaceColor,
            borderRadius: VelaVisualTokensFlutterX.controlRadius,
            border: tokens.overlayBorder,
            boxShadow: tokens.elevatedDropShadows,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              _ActionChip(
                key: const ValueKey<String>('danmaku-inline-block-keyword'),
                icon: Icons.block_rounded,
                label: '屏蔽词',
                accent: tokens.accentColor,
                onTap: onBlockKeyword,
              ),
              const _BarDivider(),
              _ActionChip(
                key: const ValueKey<String>('danmaku-inline-block-similar'),
                icon: Icons.filter_alt_outlined,
                label: '屏蔽相似',
                accent: tokens.accentColor,
                onTap: onBlockSimilar,
              ),
              const _BarDivider(),
              _ActionChip(
                key: const ValueKey<String>('danmaku-inline-copy'),
                icon: Icons.content_copy_rounded,
                label: '复制',
                accent: tokens.accentColor,
                onTap: onCopy,
              ),
              const _BarDivider(),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    if (hasCredibleSource) ...<Widget>[
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 140),
                        child: Text(
                          trimmedSource,
                          key: const ValueKey<String>(
                            'danmaku-inline-source-label',
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: tokens.textSecondaryColor,
                            fontSize: VelaVisualTokens.fontSizeCaption,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: Text(
                          '·',
                          style: TextStyle(
                            color: tokens.textMutedColor,
                            fontSize: VelaVisualTokens.fontSizeCaption,
                          ),
                        ),
                      ),
                    ],
                    Text(
                      formattedTime,
                      key: const ValueKey<String>('danmaku-inline-timestamp'),
                      style: TextStyle(
                        color: tokens.textPrimaryColor,
                        fontSize: VelaVisualTokens.fontSizeCaption,
                        fontWeight: FontWeight.w500,
                        fontFeatures: const <ui.FontFeature>[
                          ui.FontFeature.tabularFigures(),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _BarDivider extends StatelessWidget {
  const _BarDivider();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 1,
      height: 14,
      margin: const EdgeInsets.symmetric(horizontal: 3),
      color: VelaAppearanceScope.of(context).hairlineBorderColor,
    );
  }
}

class _ActionChip extends StatefulWidget {
  const _ActionChip({
    super.key,
    required this.icon,
    required this.label,
    required this.accent,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final Color accent;
  final VoidCallback onTap;

  @override
  State<_ActionChip> createState() => _ActionChipState();
}

class _ActionChipState extends State<_ActionChip> {
  bool _hovered = false;
  bool _pressed = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final badge = tokens.statusColors(widget.accent);
    final active = _pressed || _hovered;
    final bgColor = active ? badge.bg : Colors.transparent;
    final fgColor = active ? badge.fg : tokens.textPrimaryColor;

    final target = MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() {
        _hovered = false;
        _pressed = false;
      }),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) => setState(() => _pressed = true),
        onTapUp: (_) => setState(() => _pressed = false),
        onTapCancel: () => setState(() => _pressed = false),
        onTap: widget.onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          foregroundDecoration: _focused
              ? BoxDecoration(
                  border: Border.all(color: tokens.focusRingColor, width: 2),
                  borderRadius: BorderRadius.circular(VelaVisualTokens.radiusBadge),
                )
              : null,
          decoration: BoxDecoration(
            color: bgColor,
            borderRadius: BorderRadius.circular(VelaVisualTokens.radiusBadge),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(widget.icon, size: 13.5, color: fgColor),
              const SizedBox(width: 4),
              Text(
                widget.label,
                style: TextStyle(
                  color: fgColor,
                  fontSize: VelaVisualTokens.fontSizeLabel,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
        ),
      ),
    );
    return Focus(
      onFocusChange: (focused) => setState(() => _focused = focused),
      onKeyEvent: (_, event) {
        const keys = [
          SingleActivator(LogicalKeyboardKey.enter),
          SingleActivator(LogicalKeyboardKey.numpadEnter),
          SingleActivator(LogicalKeyboardKey.space),
        ];
        if (!keys.any((key) => key.accepts(event, HardwareKeyboard.instance))) {
          return KeyEventResult.ignored;
        }
        // Consume repeats without copying or adding a block rule twice.
        if (event is KeyDownEvent) widget.onTap();
        return KeyEventResult.handled;
      },
      child: Semantics(button: true, child: target),
    );
  }
}
