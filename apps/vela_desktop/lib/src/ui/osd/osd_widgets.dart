part of '../playback_osd_overlay.dart';

extension _OsdColors on VelaVisualTokens {
  Color get osdAccent => accentColor;
  Color get osdWarning => Colors.amberAccent;
}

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
  Widget build(BuildContext context) => ValueListenableBuilder<PlaybackState>(
    valueListenable: controller.playbackPositionListenable,
    builder: (context, state, _) => _speaker(state),
  );
  Widget _speaker(PlaybackState state) {
    void toggle() {
      onInteraction();
      unawaited(controller.toggleMute());
    }
    return VelaFocusableButton(
      onActivate: toggle, label: state.isMuted ? '取消静音' : '静音', selected: state.isMuted,
      child: SizedBox.square(dimension: 40,
        child: VelaInteractiveIconButton(
          icon: state.isMuted || state.volume <= 0.1
              ? Icons.volume_off_rounded
              : (state.volume < 50
                  ? Icons.volume_down_rounded
                  : Icons.volume_up_rounded),
          onHoverChanged: onHoverChanged,
          active: state.isMuted, onTap: toggle,
        ),
      ),
    );
  }
}

/// Volume and output shortcuts shown while the speaker is hovered.
class _VolumeCard extends StatelessWidget {
  const _VolumeCard({required this.controller, required this.onInteraction});

  final VelaPlayerController controller;
  final VoidCallback onInteraction;

  @override
  Widget build(BuildContext context) {
    final audio = controller.audioCoordinator;
    return ListenableBuilder(
      listenable: Listenable.merge([
        controller.playbackPositionListenable,
        audio.preferencesNotifier,
        audio.devicesNotifier,
        audio.resolutionNotifier,
      ]),
      builder: (context, _) => _buildCard(context),
    );
  }

  Widget _buildCard(BuildContext context) {
    final audio = controller.audioCoordinator;
    final preferences = audio.preferencesNotifier.value;
    final resolution = audio.resolutionNotifier.value;
    final state = controller.playbackPositionListenable.value;
    final maxVolume = preferences.volumeMax.toDouble();
    final volume = state.isMuted ? 0.0 : state.volume;
    final tokens = VelaAppearanceScope.of(context);
    return Container(
      key: const ValueKey('osd-volume-card'),
      width: 40,
      padding: const EdgeInsets.symmetric(vertical: 10),
      decoration: BoxDecoration(
        color: tokens.overlaySurfaceColor,
        borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
        border: tokens.overlayBorder,
        boxShadow: tokens.elevatedDropShadows,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            '${volume.round()}',
            style: TextStyle(
              color: volume > 100 ? tokens.osdWarning : tokens.textPrimaryColor,
              fontSize: 12,
              fontWeight: FontWeight.w600,
              fontFeatures: const [ui.FontFeature.tabularFigures()],
            ),
          ),
          if (volume > 100)
            Text(
              '削波风险',
              key: const ValueKey('osd-volume-clipping'),
              textAlign: TextAlign.center,
              style: TextStyle(
                color: tokens.osdWarning,
                fontSize: VelaTypographyTokens.caption,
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
                    thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                    overlayShape: SliderComponentShape.noOverlay,
                    activeTrackColor: tokens.osdAccent,
                    inactiveTrackColor: tokens.hairlineBorderColor,
                    thumbColor: tokens.osdAccent,
                  ),
                  child: Slider(
                    key: const ValueKey('osd-volume-slider'),
                    value: volume.clamp(0.0, maxVolume),
                    max: maxVolume,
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
          VelaInteractiveIconButton(
            tooltip: '夜间均衡',
            icon: Icons.nights_stay_rounded,
            iconSize: 16,
            active: preferences.nightNormalizeEnabled,
            activeColor: tokens.osdAccent,
            enabled: !resolution.dspGrayedByBitstream,
            onTap: () {
              onInteraction();
              unawaited(audio.setNightNormalize(!preferences.nightNormalizeEnabled));
            },
          ),
          PopupMenuButton<String>(
            tooltip: '输出设备',
            initialValue: preferences.deviceName,
            color: tokens.surfaceColor,
            icon: Icon(Icons.headphones_rounded, size: 16, color: tokens.osdAccent),
            onOpened: onInteraction,
            itemBuilder: (context) => [
              for (final device in audio.devicesNotifier.value)
                PopupMenuItem(
                  value: device.name,
                  // The menu route can outlive the hover card.
                  onTap: () => unawaited(audio.setAudioDevice(device.name)),
                  child: Text(device.description, overflow: TextOverflow.ellipsis),
                ),
            ],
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
    this.active = false, this.enabled = true,
    this.rotateOnHoverDegrees = 0.0,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback onTap;
  final double iconSize, rotateOnHoverDegrees;
  final bool active, enabled;

  @override
  Widget build(BuildContext context) => VelaFocusableButton(
    onActivate: enabled ? onTap : null, selected: active,
    child: VelaInteractiveIconButton(
      tooltip: tooltip, icon: icon, onTap: onTap, iconSize: iconSize,
      active: active, enabled: enabled,
      activeColor: VelaAppearanceScope.of(context).osdAccent,
      rotateOnHoverDegrees: rotateOnHoverDegrees,
    ),
  );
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
  Widget build(BuildContext context) => VelaInteractivePillButton(
      label: label,
      active: active,
      accent: accent,
      onTap: onTap,
      tooltip: tooltip,
      leadingIcon: leadingIcon,
      rotateIconOnHoverDegrees: rotateIconOnHoverDegrees,
    );
}

String _formatOsdTime(Duration d) {
  if (d <= Duration.zero) return '00:00';
  final s = d.inSeconds;
  final h = s ~/ 3600;
  final m = (s % 3600) ~/ 60;
  final sec = s % 60;
  if (h > 0) return '$h:${m.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}';
  return '${m.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}';
}
