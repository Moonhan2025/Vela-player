// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import 'slot_labels.dart';

/// Stable accent colour for one [EnhancementActivation] value.
///
/// Kept in one place so the empty-stage capsule, the i/T row and the control
/// centre panes cannot drift apart:
/// - active: teal-green (running)
/// - ready: blue (S0 passthrough, healthy)
/// - blocked / notConfigured / bypassed: amber (needs attention)
/// - disabled: grey
Color enhancementActivationColor(EnhancementActivation activation) {
  return switch (activation) {
    EnhancementActivation.active => const Color(0xFF00C9A7),
    EnhancementActivation.ready => const Color(0xFF00AEEC),
    EnhancementActivation.notConfigured ||
    EnhancementActivation.blocked ||
    EnhancementActivation.bypassed => const Color(0xFFFFB74D),
    EnhancementActivation.disabled => const Color(0xFF8A8F98),
  };
}

IconData enhancementActivationIcon(EnhancementActivation activation) {
  return switch (activation) {
    EnhancementActivation.active => Icons.auto_awesome_rounded,
    EnhancementActivation.ready => Icons.movie_filter_rounded,
    EnhancementActivation.notConfigured => Icons.tune_rounded,
    EnhancementActivation.blocked => Icons.report_gmailerrorred_rounded,
    EnhancementActivation.bypassed => Icons.swap_horiz_rounded,
    EnhancementActivation.disabled => Icons.power_settings_new_rounded,
  };
}

/// Short, non-alarmist hardware line reused by the capsule tooltip and the
/// enhancement pane.
const String kEnhancementHardwareNote =
    '官方验证基线 RTX 40（sm89），RTX 20/30 可尝试运行，非 NVIDIA 显卡保持原画直通';

/// Compact enhancement-status pill.
///
/// Pure presentation: it holds no state, never calls the controller and never
/// opens/closes overlays. Tapping is delegated to [onTap] so the empty-stage
/// workbench can route it to the control centre.
///
/// The capsule is safe inside a `Wrap` at narrow widths: the label shrinks
/// with an ellipsis instead of raising a RenderFlex overflow.
class EnhancementStatusCapsule extends StatelessWidget {
  const EnhancementStatusCapsule({
    super.key,
    required this.status,
    this.onTap,
  });

  final EnhancementStatus status;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final color = enhancementActivationColor(status.activation);
    final label = enhancementStatusLabel(status);
    return Semantics(
      label: '增强状态：$label',
      button: onTap != null,
      child: MouseRegion(
        cursor:
            onTap == null ? MouseCursor.defer : SystemMouseCursors.click,
        child: GestureDetector(
          key: ValueKey<String>(
            'enhancement-status-capsule-${status.activation.name}',
          ),
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: color.withValues(alpha: 0.38)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(
                  enhancementActivationIcon(status.activation),
                  size: 15,
                  color: color,
                ),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: color,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (status.isBypassed) ...<Widget>[
                  const SizedBox(width: 4),
                  Icon(
                    Icons.info_outline_rounded,
                    size: 13,
                    color: color.withValues(alpha: 0.9),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
