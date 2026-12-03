part of '../playback_osd_overlay.dart';

class _VolumeControl extends StatelessWidget {
  const _VolumeControl({
    required this.controller,
    required this.onInteraction,
    required this.onHoverChanged,
  });

  final VelaPlayerController controller;
  final VoidCallback onInteraction;
  final ValueChanged<bool> onHoverChanged;

  @override
  Widget build(BuildContext context) {
    final state = controller.playbackState;
    return SizedBox(
      width: 40,
      height: 40,
      child: VelaInteractiveIconButton(
        icon: state.isMuted || state.volume <= 0.1
            ? Icons.volume_off_rounded
            : (state.volume < 50
                ? Icons.volume_down_rounded
                : Icons.volume_up_rounded),
        onHoverChanged: onHoverChanged,
        onTap: () {
          onInteraction();
          unawaited(controller.toggleMute());
        },
      ),
    );
  }
}

/// Bilibili-style volume card: a narrow vertical slider with the numeric
/// level on top, shown while the speaker is hovered.
class _VolumeCard extends StatelessWidget {
  const _VolumeCard({
    required this.controller,
    required this.onInteraction,
  });

  final VelaPlayerController controller;
  final VoidCallback onInteraction;

  @override
  Widget build(BuildContext context) {
    final state = controller.playbackState;
    return Container(
      width: 40,
      padding: const EdgeInsets.symmetric(vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xE6111319),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: const Color(0x2EFFFFFF)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            '${state.isMuted ? 0 : state.volume.round()}',
            style: const TextStyle(
              color: Colors.white,
              fontSize: 12,
              fontWeight: FontWeight.w600,
              fontFeatures: <ui.FontFeature>[
                ui.FontFeature.tabularFigures(),
              ],
            ),
          ),
          const SizedBox(height: 8),
          SizedBox(
            width: 40,
            height: 116,
            child: RotatedBox(
              quarterTurns: 3,
              child: SizedBox(
                width: 116,
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 3,
                    thumbShape: const RoundSliderThumbShape(
                      enabledThumbRadius: 6,
                    ),
                    overlayShape: SliderComponentShape.noOverlay,
                    activeTrackColor: const Color(0xFF00AEEC),
                    inactiveTrackColor: const Color(0x33FFFFFF),
                    thumbColor: const Color(0xFF00AEEC),
                  ),
                  child: Slider(
                    value: state.isMuted ? 0.0 : state.volume.clamp(0.0, 100.0),
                    max: 100.0,
                    onChanged: (v) {
                      onInteraction();
                      if (state.isMuted && v > 0) {
                        unawaited(controller.toggleMute());
                      }
                      unawaited(controller.setVolume(v));
                    },
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _OsdIconButton extends StatelessWidget {
  const _OsdIconButton({
    required this.tooltip,
    required this.icon,
    required this.onTap,
    this.iconSize = 24,
    this.active = false,
    this.rotateOnHoverDegrees = 0.0,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback onTap;
  final double iconSize;
  final bool active;
  final double rotateOnHoverDegrees;

  @override
  Widget build(BuildContext context) {
    return VelaInteractiveIconButton(
      tooltip: tooltip,
      icon: icon,
      onTap: onTap,
      iconSize: iconSize,
      active: active,
      rotateOnHoverDegrees: rotateOnHoverDegrees,
    );
  }
}

class _OsdPillButton extends StatelessWidget {
  const _OsdPillButton({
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
  Widget build(BuildContext context) {
    return VelaInteractivePillButton(
      label: label,
      active: active,
      accent: accent,
      onTap: onTap,
      tooltip: tooltip,
      leadingIcon: leadingIcon,
      rotateIconOnHoverDegrees: rotateIconOnHoverDegrees,
    );
  }
}

String _formatOsdTime(Duration d) {
  if (d <= Duration.zero) return '00:00';
  final s = d.inSeconds;
  final h = s ~/ 3600;
  final m = (s % 3600) ~/ 60;
  final sec = s % 60;
  if (h > 0) {
    return '$h:${m.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}';
  }
  return '${m.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}';
}
