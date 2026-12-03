import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../app/audio_coordinator.dart';
import '../appearance_tokens_ext.dart';
import 'control_center_widgets.dart';

class AudioSettingsPane extends StatefulWidget {
  const AudioSettingsPane({super.key, required this.coordinator});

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
    _confirming = true;
    try {
      final tokens = VelaAppearanceScope.of(context);
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          backgroundColor: tokens.surfaceColor,
          scrollable: true,
          title: Text(title),
          content: Text(warning),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('取消'),
            ),
            TextButton(
              style: TextButton.styleFrom(foregroundColor: tokens.accentColor),
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('确认开启'),
            ),
          ],
        ),
      );
      if (mounted && confirmed == true) await apply(true);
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
      return Theme(
        data: theme.copyWith(
          colorScheme: theme.colorScheme.copyWith(primary: tokens.accentColor),
        ),
        child: ControlCenterPanelBody(
          key: const ValueKey('control-center-audio-pane'),
          children: [
            const ControlCenterPaneHeader(
              icon: Icons.graphic_eq_rounded,
              title: '音频设置',
              subtitle: '管理输出设备、同步和声音处理。',
            ),
            const SizedBox(height: 14),
            const ControlCenterSectionTitle(title: '输出设备'),
            _outputDevice(preferences),
            const SizedBox(height: 8),
            _delaySettings(),
            const SizedBox(height: 14),
            const ControlCenterSectionTitle(title: '增益与声道'),
            ControlCenterCard(
              child: Column(
                children: [
                  VelaSettingRow(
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
                  VelaSettingRow(
                    label: '声道布局',
                    control: DropdownButton<AudioChannelLayout>(
                      isExpanded: true,
                      value: preferences.channelLayout,
                      items: [
                        for (final layout in AudioChannelLayout.values)
                          DropdownMenuItem(
                            value: layout,
                            child: Text(layout.displayLabel),
                          ),
                      ],
                      onChanged: (layout) {
                        if (layout != null) unawaited(_audio.setChannelLayout(layout));
                      },
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 8),
            ControlCenterSwitchRow(
              label: '多声道下混补偿',
              value: preferences.normalizeDownmix,
              onChanged: (value) => unawaited(_audio.setNormalizeDownmix(value)),
            ),
            const SizedBox(height: 8),
            ControlCenterSwitchRow(
              label: '倍速音调保护',
              value: preferences.pitchCorrectionEnabled,
              onChanged: (value) => unawaited(_audio.setPitchCorrection(value)),
            ),
            const SizedBox(height: 14),
            const ControlCenterSectionTitle(title: '独占与直通'),
            ControlCenterSwitchRow(
              label: 'WASAPI 独占模式',
              switchKey: const ValueKey('audio-wasapi-exclusive'),
              value: preferences.wasapiExclusiveEnabled,
              onChanged: (enabled) => unawaited(_setOutputMode(
                enabled: enabled,
                title: '开启 WASAPI 独占模式？',
                warning: 'Vela 将独占声卡，其他应用可能无声。若独占初始化失败，将自动退回共享模式。',
                apply: _audio.setWasapiExclusive,
              )),
            ),
            if (_audio.exclusiveFallbackActiveNotifier.value)
              _status('独占模式不可用，已自动退回共享模式。'),
            const SizedBox(height: 8),
            ControlCenterSwitchRow(
              label: '源码直通（S/PDIF Bitstream）',
              switchKey: const ValueKey('audio-spdif'),
              value: preferences.spdifEnabled,
              onChanged: (enabled) => unawaited(_setOutputMode(
                enabled: enabled,
                title: '开启源码直通？',
                warning: '音频将交由支持相应格式的功放解码。直通时会旁路 EQ 和夜间均衡，非 1.0x 倍速会临时退回 PCM。',
                apply: _audio.setSpdifEnabled,
              )),
            ),
            if (resolution.spdifBypassedBySpeed)
              _status('当前非 1.0x 倍速，源码直通已临时退回 PCM'),
            const SizedBox(height: 14),
            const ControlCenterSectionTitle(title: '软件音效'),
            if (!dspEnabled) _status('源码直通模式下已旁路软件音效'),
            ControlCenterSwitchRow(
              label: '夜间动态均衡',
              switchKey: const ValueKey('audio-night-normalize'),
              enabled: dspEnabled,
              value: preferences.nightNormalizeEnabled,
              onChanged: (value) => unawaited(_audio.setNightNormalize(value)),
            ),
            const SizedBox(height: 8),
            _equalizer(preferences.eq, dspEnabled),
          ],
        ),
      );
    },
  );

  Widget _outputDevice(AudioPreferences preferences) {
    final devices = _audio.devicesNotifier.value;
    final selected = preferences.deviceName;
    return ControlCenterCard(
      child: VelaSettingRow(
        label: '输出设备',
        control: Row(
          children: [
            Expanded(
              child: DropdownButton<String>(
                key: const ValueKey('audio-output-device'),
                isExpanded: true,
                value: selected,
                items: [
                  for (final device in devices)
                    DropdownMenuItem(
                      value: device.name,
                      child: Text(device.description, overflow: TextOverflow.ellipsis),
                    ),
                  if (!devices.any((device) => device.name == selected))
                    DropdownMenuItem(
                      value: selected,
                      enabled: false,
                      child: const Text('上次选择的设备不可用', overflow: TextOverflow.ellipsis),
                    ),
                ],
                onChanged: (name) {
                  if (name != null) unawaited(_audio.setAudioDevice(name));
                },
              ),
            ),
            IconButton(
              tooltip: '刷新设备列表',
              onPressed: () => unawaited(_audio.refreshAudioDevices()),
              icon: const Icon(Icons.refresh_rounded),
            ),
          ],
        ),
      ),
    );
  }

  Widget _delaySettings() {
    final seconds = _audio.delaySecondsNotifier.value;
    return ControlCenterCard(
      child: Column(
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
          const Text(
            '延迟按当前设备记忆',
            style: TextStyle(color: Colors.white54, fontSize: VelaTypographyTokens.caption),
          ),
          const SizedBox(height: 6),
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
              OutlinedButton(
                onPressed: () => unawaited(_audio.adjustAudioDelay(-0.01)),
                child: const Text('−10 ms'),
              ),
              OutlinedButton(
                onPressed: () => unawaited(_audio.adjustAudioDelay(0.01)),
                child: const Text('+10 ms'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _equalizer(AudioEqualizerConfig eq, bool enabled) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ControlCenterSwitchRow(
          label: '10 段均衡器',
          switchKey: const ValueKey('audio-eq-enabled'),
          enabled: enabled,
          value: eq.enabled,
          onChanged: (value) => unawaited(_audio.setEqEnabled(value)),
        ),
        const SizedBox(height: 8),
        ControlCenterCard(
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
              TextButton.icon(
                key: const ValueKey('audio-expand-eq'),
                onPressed: () => setState(() => _eqExpanded = !_eqExpanded),
                icon: Icon(_eqExpanded ? Icons.expand_less : Icons.expand_more),
                label: Text(_eqExpanded ? '收起频段' : '展开 10 段均衡器'),
              ),
              if (_eqExpanded)
                for (var i = 0; i < kAudioEqFrequenciesHz.length; i++)
                  _EqualizerBand(
                    key: ValueKey((eq.preset, i)),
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
  }) => ChoiceChip(
    label: Text(label),
    selected: selected,
    onSelected: onSelected == null ? null : (_) => unawaited(onSelected()),
  );

  Widget _status(String message) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
    child: Text(message, style: const TextStyle(color: Colors.white70)),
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

  @override
  Widget build(BuildContext context) {
    final hz = kAudioEqFrequenciesHz[widget.index];
    final gain = _preview ?? widget.gain;
    final commit = widget.onCommit;
    return VelaSettingRow(
      label: hz < 1000 ? '$hz Hz' : '${hz ~/ 1000} kHz',
      control: Row(
        children: [
          Expanded(
            child: Slider(
              key: ValueKey('audio-eq-band-${widget.index}'),
              value: gain,
              min: AudioEqualizerConfig.minGainDb,
              max: AudioEqualizerConfig.maxGainDb,
              divisions: 48,
              label: '${gain.toStringAsFixed(1)} dB',
              onChanged: commit == null ? null : (value) {
                setState(() => _preview = value);
              },
              onChangeEnd: commit == null ? null : (value) async {
                try {
                  await commit(widget.index, value);
                } finally {
                  if (mounted && _preview == value) setState(() => _preview = null);
                }
              },
            ),
          ),
          SizedBox(
            width: 58,
            child: Text(
              '${gain.toStringAsFixed(1)} dB',
              textAlign: TextAlign.right,
              style: const TextStyle(
                color: Colors.white54,
                fontSize: VelaTypographyTokens.caption,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
