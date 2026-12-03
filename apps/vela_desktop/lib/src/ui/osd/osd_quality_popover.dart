part of '../playback_osd_overlay.dart';

bool _hasEnhancementStatusWarning(EnhancementStatus status) =>
    status.isBypassed || status.needsSetup;

class _QualitySlotPopover extends StatefulWidget {
  const _QualitySlotPopover({
    required this.controller,
    this.onOpenEnhancementCenter,
  });

  final VelaPlayerController controller;
  final VoidCallback? onOpenEnhancementCenter;

  @override
  State<_QualitySlotPopover> createState() => _QualitySlotPopoverState();
}

class _QualitySlotPopoverState extends State<_QualitySlotPopover> {
  final _scrollController = ScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final enhancement = controller.enhancementCoordinator;
    final tokens = VelaAppearanceScope.of(context);
    final radius = BorderRadius.circular(VelaVisualTokens.radiusCard);

    return ClipRRect(
      borderRadius: radius,
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(sigmaX: 18, sigmaY: 18),
        child: Container(
          width: 340,
          constraints: const BoxConstraints(maxHeight: 340),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: tokens.surfaceColor.withValues(alpha: 0.92),
            borderRadius: radius,
            border: Border.all(color: tokens.hairlineBorderColor),
          ),
          child: ListenableBuilder(
            listenable: Listenable.merge([
              enhancement.statusNotifier,
              enhancement.activeSlotNotifier,
              enhancement.qualitySlotsNotifier,
              enhancement.filterFailedNotifier,
              enhancement.busyNotifier,
            ]),
            builder: (context, _) {
              final status = enhancement.statusNotifier.value;
              final filterFailed = enhancement.filterFailedNotifier.value;
              final slots = enhancement.qualitySlotsNotifier.value;
              final warning = switch (status.activation) {
                EnhancementActivation.bypassed => status.headline,
                _ when filterFailed => '增强滤镜失效，已回退原画',
                EnhancementActivation.blocked => status.preflight.blockingItems.isNotEmpty
                    ? '增强缺件，已回退原画'
                    : '增强不可用，已回退原画',
                EnhancementActivation.notConfigured => status.headline,
                _ => null,
              };

              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Icon(Icons.auto_fix_high_rounded, size: 16, color: tokens.accentColor),
                      const SizedBox(width: 6),
                      const Text(
                        '画质',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: VelaVisualTokens.fontSizeTitle,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                  if (warning != null) ...[
                    const SizedBox(height: 6),
                    Text(
                      warning,
                      key: const ValueKey<String>('quality-popover-status-banner'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: enhancementActivationColor(
                          filterFailed && !status.isBypassed
                              ? EnhancementActivation.blocked
                              : status.activation,
                        ),
                        fontSize: VelaVisualTokens.fontSizeCaption,
                      ),
                    ),
                  ],
                  const SizedBox(height: 8),
                  Flexible(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 5 * 36),
                      child: Scrollbar(
                        controller: _scrollController,
                        thumbVisibility: slots.length > 5,
                        thickness: 3,
                        child: SingleChildScrollView(
                          controller: _scrollController,
                          child: Column(
                            children: [
                              for (final slot in slots)
                                _buildSlotTile(
                                  slot,
                                  selected: slot.slotIndex == enhancement.activeSlot,
                                  accent: tokens.accentColor,
                                  inactiveFill: tokens.insetSurfaceColor,
                                  onTap: controller.busy
                                      ? null
                                      : () => unawaited(controller.switchQualitySlot(slot.slotIndex)),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (widget.onOpenEnhancementCenter != null) ...[
                    Divider(color: tokens.hairlineBorderColor, height: 12),
                    InkWell(
                      key: const ValueKey<String>('quality-open-enhancement-center'),
                      borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
                      onTap: widget.onOpenEnhancementCenter,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                        child: Row(
                          children: [
                            Icon(Icons.auto_awesome_rounded, size: 15, color: tokens.accentColor),
                            const SizedBox(width: 8),
                            const Expanded(
                              child: Text(
                                '画质设置',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: VelaVisualTokens.fontSizeLabel,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            Icon(Icons.chevron_right_rounded, size: 17, color: tokens.accentColor),
                          ],
                        ),
                      ),
                    ),
                  ],
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildSlotTile(
    QualitySlotSpec slot, {
    required bool selected,
    required Color accent,
    required Color inactiveFill,
    required VoidCallback? onTap,
  }) {
    final radius = BorderRadius.circular(VelaVisualTokens.radiusControl);
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: InkWell(
        borderRadius: radius,
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: selected ? accent.withValues(alpha: 0.16) : inactiveFill,
            borderRadius: radius,
            border: Border.all(
              color: selected ? accent.withValues(alpha: 0.67) : Colors.transparent,
            ),
          ),
          child: Row(
            children: [
              Icon(
                selected ? Icons.radio_button_checked : Icons.radio_button_off,
                size: 15,
                color: selected ? accent : Colors.white54,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  qualitySlotPrimaryLabel(slot),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: VelaVisualTokens.fontSizeLabel,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
