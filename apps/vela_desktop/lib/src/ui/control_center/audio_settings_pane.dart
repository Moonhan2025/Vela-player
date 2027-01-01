import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../app/playback_orchestrator/index.dart';
import '../appearance_tokens_ext.dart';
import 'control_center_widgets.dart';

class AudioSettingsPane extends StatefulWidget {
  const AudioSettingsPane({super.key, required this.coordinator, this.languageSettings});
  final Widget? languageSettings;

  final AudioCoordinator coordinator;

  @override
  State<AudioSettingsPane> createState() => _AudioSettingsPaneState();
}

class _AudioSettingsPaneState extends State<AudioSettingsPane> {
  bool _eqExpanded = false;
  bool _confirming = false;

  AudioCoordinator get _audio => widget.coordinator;

  Future<void> _setOutputMode({
    required bool enabled,
    required String title,
    required String warning,
    required Future<void> Function(bool) apply,
  }) async {
    if (_confirming) return;
    if (!enabled) {
      await apply(false);
      return;
    }
    final owner = _audio;
    _confirming = true;
    try {
      final tokens = VelaAppearanceScope.of(context);
      final confirmed = await showControlCenterDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          backgroundColor: tokens.surfaceColor,
          scrollable: true,
          title: Text(title),
          content: Text(warning),
          actions: [
            ControlCenterActionButton(
              variant: ControlCenterActionVariant.text,
              label: '取消',
              onPressed: () => Navigator.of(context).pop(false),
            ),
            ControlCenterActionButton(
              variant: ControlCenterActionVariant.primary,
              label: '确认开启',
              onPressed: () => Navigator.of(context).pop(true),
            ),
          ],
        ),
      );
      if (mounted && identical(owner, _audio) && confirmed == true) await apply(true);
    } finally {
      _confirming = false;
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      _audio.preferencesNotifier,
      _audio.devicesNotifier,
      _audio.delaySecondsNotifier,
      _audio.resolutionNotifier,
      _audio.exclusiveFallbackActiveNotifier,
    ]),
    builder: (context, _) {
      final tokens = VelaAppearanceScope.of(context);
      final theme = Theme.of(context);
      final preferences = _audio.preferencesNotifier.value;
      final resolution = _audio.resolutionNotifier.value;
      final dspEnabled = !resolution.dspGrayedByBitstream;
      const rowPadding = EdgeInsets.symmetric(horizontal: 16, vertical: 10);
      const switchPadding = EdgeInsets.symmetric(horizontal: 16, vertical: 2);
      return Theme(
        data: theme.copyWith(
          colorScheme: theme.colorScheme.copyWith(
            primary: tokens.actionAccentColor,
            onPrimary: tokens.onActionAccentColor,
          ),
        ),
        child: ControlCenterPanelBody(
          key: const ValueKey('control-center-audio-pane'),
          children: [
            if (widget.languageSettings != null) widget.languageSettings!,
            const ControlCenterSectionTitle(title: '输出设备'),
            ControlCenterGroupedCard(
              children: [
                Padding(
                  padding: rowPadding,
                  child: _outputDevice(preferences),
                ),
                Padding(
                  padding: rowPadding,
                  child: _delaySettings(),
                ),
              ],
            ),
            const SizedBox(height: 28),
            const ControlCenterSectionTitle(title: '增益与声道'),
            ControlCenterGroupedCard(
              children: [
                Padding(
                  padding: rowPadding,
                  child: VelaSettingRow(
                    label: '音量上限',
                    control: Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final limit in kSupportedVolumeMaxLimits)
                          _choice(
                            '$limit%',
                            selected: preferences.volumeMax == limit,
                            onSelected: () => _audio.setVolumeMax(limit),
                          ),
                      ],
                    ),
                  ),
                ),
                Padding(
                  padding: rowPadding,
                  child: VelaSettingRow(
                    label: '声道布局',
                    control: ControlCenterDropdown<AudioChannelLayout>(
                      value: preferences.channelLayout,
                      items: [
                        for (final layout in AudioChannelLayout.values)
                          ControlCenterOption(layout, layout.displayLabel),
                      ],
                      onChanged: (layout) =>
                          unawaited(_audio.setChannelLayout(layout)),
                    ),
                  ),
                ),
                ControlCenterSwitchRow(
                  label: '多声道下混补偿',
                  value: preferences.normalizeDownmix,
                  card: false,
                  contentPadding: switchPadding,
                  onChanged: (value) =>
                      unawaited(_audio.setNormalizeDownmix(value)),
                ),
                ControlCenterSwitchRow(
                  label: '倍速音调保护',
                  value: preferences.pitchCorrectionEnabled,
                  card: false,
                  contentPadding: switchPadding,
                  onChanged: (value) =>
                      unawaited(_audio.setPitchCorrection(value)),
                ),
              ],
            ),
            const SizedBox(height: 28),
            const ControlCenterSectionTitle(title: '独占与直通'),
            ControlCenterGroupedCard(
              children: [
                ControlCenterSwitchRow(
                  label: 'WASAPI 独占模式',
                  switchKey: const ValueKey('audio-wasapi-exclusive'),
                  value: preferences.wasapiExclusiveEnabled,
                  card: false,
                  contentPadding: switchPadding,
                  onChanged: (enabled) => unawaited(_setOutputMode(
                    enabled: enabled,
                    title: '开启 WASAPI 独占模式？',
                    warning: 'Vela 将独占声卡，其他应用可能无声。若独占初始化失败，将自动退回共享模式。',
                    apply: _audio.setWasapiExclusive,
                  )),
                ),
                if (_audio.exclusiveFallbackActiveNotifier.value)
                  _status('独占模式不可用，已自动退回共享模式。'),
                ControlCenterSwitchRow(
                  label: '源码直通',
                  switchKey: const ValueKey('audio-spdif'),
                  value: preferences.spdifEnabled,
                  card: false,
                  contentPadding: switchPadding,
                  onChanged: (enabled) => unawaited(_setOutputMode(
                    enabled: enabled,
                    title: '开启源码直通？',
                    warning:
                        '音频将交由支持相应格式的功放解码。直通时会旁路 EQ 和夜间均衡，非 1.0x 倍速会临时退回 PCM。',
                    apply: _audio.setSpdifEnabled,
                  )),
                ),
                if (resolution.spdifBypassedBySpeed)
                  _status('当前非 1.0x 倍速，源码直通已临时退回 PCM')
                else if (preferences.spdifEnabled && !resolution.effectiveSpdif)
                  _status('音频设备已断开，源码直通已临时退回 PCM'),
              ],
            ),
            const SizedBox(height: 28),
            const ControlCenterSectionTitle(title: '软件音效'),
            if (!dspEnabled) _status('源码直通模式下已旁路软件音效'),
            ControlCenterGroupedCard(
              children: [
                ControlCenterSwitchRow(
                  label: '夜间动态均衡',
                  switchKey: const ValueKey('audio-night-normalize'),
                  enabled: dspEnabled,
                  value: preferences.nightNormalizeEnabled,
                  card: false,
                  contentPadding: switchPadding,
                  onChanged: (value) => unawaited(_audio.setNightNormalize(value)),
                ),
                _equalizer(preferences.eq, dspEnabled),
              ],
            ),
          ],
        ),
      );
    },
  );

  Widget _outputDevice(AudioPreferences preferences) {
    final devices = _audio.devicesNotifier.value;
    final selected = preferences.deviceName;
    return VelaSettingRow(
      label: '输出设备',
      control: Row(
        children: [
          Expanded(
            child: ControlCenterDropdown<String>(
              key: const ValueKey('audio-output-device'),
              value: selected,
              items: [
                for (final device in devices)
                  ControlCenterOption(device.name, device.description),
                if (!devices.any((device) => device.name == selected))
                  ControlCenterOption(selected, '上次选择的设备不可用', enabled: false),
              ],
              onChanged: (name) => unawaited(_audio.setAudioDevice(name)),
            ),
          ),
          const SizedBox(width: 4),
          IconButton(
            tooltip: '刷新设备列表',
            style: IconButton.styleFrom(
              shape: const RoundedRectangleBorder(
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
              ),
            ),
            onPressed: () => unawaited(_audio.refreshAudioDevices()),
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
    );
  }

  Widget _delaySettings() {
    final seconds = _audio.delaySecondsNotifier.value;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ControlCenterSliderRow(
          label: '音频延迟',
          value: seconds,
          min: -10,
          max: 10,
          displayValue: '${(seconds * 1000).round()} ms',
          onChanged: (value) => unawaited(_audio.setAudioDelay(value)),
        ),
        Text(
          '延迟按当前设备记忆',
          style: TextStyle(
            color: VelaAppearanceScope.of(context).textMutedColor,
            fontSize: VelaTypographyTokens.label,
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final preset in kQuickAudioDelayPresetsSeconds)
              _choice(
                '${preset > 0 ? '+' : ''}${(preset * 1000).round()} ms',
                selected: (seconds - preset).abs() < 0.001,
                onSelected: () => _audio.setAudioDelay(preset),
              ),
            ControlCenterActionButton(
              label: '−10 ms',
              onPressed: () => unawaited(_audio.adjustAudioDelay(-0.01)),
            ),
            ControlCenterActionButton(
              label: '+10 ms',
              onPressed: () => unawaited(_audio.adjustAudioDelay(0.01)),
            ),
          ],
        ),
      ],
    );
  }

  Widget _equalizer(AudioEqualizerConfig eq, bool enabled) {
    final tokens = VelaAppearanceScope.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ControlCenterSwitchRow(
          label: '10 段均衡器',
          switchKey: const ValueKey('audio-eq-enabled'),
          enabled: enabled,
          value: eq.enabled,
          card: false,
          contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
          onChanged: (value) => unawaited(_audio.setEqEnabled(value)),
        ),
        Divider(height: 1, thickness: 1, color: tokens.hairlineBorderColor),
        Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final preset in AudioEqPreset.values)
                    if (preset != AudioEqPreset.custom || eq.preset == preset)
                      _choice(
                        preset.displayLabel,
                        selected: eq.preset == preset,
                        onSelected: enabled && preset != AudioEqPreset.custom
                            ? () => _audio.setEqPreset(preset)
                            : null,
                      ),
                ],
              ),
              const SizedBox(height: 6),
              ControlCenterActionButton(
                buttonKey: const ValueKey('audio-expand-eq'),
                variant: ControlCenterActionVariant.text,
                icon: _eqExpanded ? Icons.expand_less : Icons.expand_more,
                label: _eqExpanded ? '收起频段' : '展开 10 段均衡器',
                onPressed: () => setState(() => _eqExpanded = !_eqExpanded),
              ),
              if (_eqExpanded)
                for (var i = 0; i < kAudioEqFrequenciesHz.length; i++)
                  _EqualizerBand(
                    key: ValueKey((_audio, eq.preset, i)),
                    index: i,
                    gain: eq.bandGainsDb[i],
                    onCommit: enabled ? _audio.setEqBandGain : null,
                  ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _choice(
    String label, {
    required bool selected,
    required Future<void> Function()? onSelected,
  }) {
    final tokens = VelaAppearanceScope.of(context);
    final badge = tokens.statusColors(tokens.accentColor);
    return ChoiceChip(
      label: Text(label),
      selected: selected,
      showCheckmark: false,
      shape: const RoundedRectangleBorder(
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
      ),
      side: tokens.isLight
          ? BorderSide.none
          : BorderSide(
              color: selected ? badge.border : tokens.hairlineBorderColor,
            ),
      backgroundColor: tokens.isLight
          ? tokens.insetSurfaceColor
          : tokens.controlFillColor,
      disabledColor: tokens.insetSurfaceColor,
      selectedColor: tokens.isLight ? tokens.accentSelectedBgColor : badge.bg,
      checkmarkColor: badge.fg,
      labelStyle: TextStyle(
        fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
        color: selected
            ? (tokens.isLight ? tokens.accentTextColor : badge.fg)
            : onSelected == null
            ? tokens.textMutedColor
            : (tokens.isLight ? tokens.textSecondaryColor : tokens.textPrimaryColor),
      ),
      chipAnimationStyle: controlCenterChipAnimation(tokens),
      onSelected: onSelected == null ? null : (_) => unawaited(onSelected()),
    );
  }

  Widget _status(String message) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
    child: Text(message, style: TextStyle(color: VelaAppearanceScope.of(context).textSecondaryColor)),
  );
}

class _EqualizerBand extends StatefulWidget {
  const _EqualizerBand({
    super.key,
    required this.index,
    required this.gain,
    required this.onCommit,
  });

  final int index;
  final double gain;
  final Future<void> Function(int, double)? onCommit;

  @override
  State<_EqualizerBand> createState() => _EqualizerBandState();
}

class _EqualizerBandState extends State<_EqualizerBand> {
  double? _preview;
  int _edit = 0;

  @override
  void didUpdateWidget(_EqualizerBand oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.onCommit == null) {
      _edit++;
      _preview = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final hz = kAudioEqFrequenciesHz[widget.index];
    final gain = _preview ?? widget.gain;
    final commit = widget.onCommit;
    return ControlCenterSliderRow(
      sliderKey: ValueKey('audio-eq-band-${widget.index}'),
      label: hz < 1000 ? '$hz Hz' : '${hz ~/ 1000} kHz',
      value: gain,
      min: AudioEqualizerConfig.minGainDb,
      max: AudioEqualizerConfig.maxGainDb,
      divisions: 48,
      sliderLabel: '${gain.toStringAsFixed(1)} dB',
      displayValue: '${gain.toStringAsFixed(1)} dB',
      enabled: commit != null,
      onChanged: commit == null
          ? null
          : (value) {
              _edit++;
              setState(() => _preview = value);
            },
      onChangeEnd: commit == null
          ? null
          : (value) async {
              if (widget.onCommit == null) return;
              final edit = _edit;
              try {
                await commit(widget.index, value);
              } finally {
                if (mounted && edit == _edit) {
                  setState(() => _preview = null);
                }
              }
            },
    );
  }
}
