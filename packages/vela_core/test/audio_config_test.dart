import 'dart:convert';

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  group('AudioDeviceInfo', () {
    test('decodes mpv lists with canonical auto first and unique device names', () {
      final raw = [
        {'name': 'wasapi/speakers', 'description': 'Speakers'},
        {'name': 'auto', 'description': 'Default'},
        {'name': 'wasapi/speakers', 'description': 'Duplicate'},
        {'name': 'wasapi/headphones'},
        {'name': 123},
        {'name': ' '},
        null,
      ];
      const expected = [
        AudioDeviceInfo.autoDevice,
        AudioDeviceInfo(name: 'wasapi/speakers', description: 'Speakers'),
        AudioDeviceInfo(name: 'wasapi/headphones', description: 'wasapi/headphones'),
      ];
      final decoded = AudioDeviceInfo.parseMpvDeviceList(jsonEncode(raw));
      expect(decoded, expected);
      expect(decoded.first.isAuto, isTrue);
      expect(decoded.last.isAuto, isFalse);
      expect(decoded.last.hashCode, expected.last.hashCode);
      expect(AudioDeviceInfo.parseMpvDeviceList(raw), decoded);
      expect(() => decoded.clear(), throwsUnsupportedError);
    });

    test('bad or empty device lists retain the auto option', () {
      for (final raw in [null, 'bad json', '{}', <Object?>[], [false]]) {
        expect(AudioDeviceInfo.parseMpvDeviceList(raw), [AudioDeviceInfo.autoDevice]);
      }
    });
  });

  group('AudioEqualizerConfig', () {
    test('non-flat EQ preset yields typed double bands', () {
      expect(AudioEqualizerConfig.gainsForPreset(AudioEqPreset.clearVocal)[0], -3.0);
    });

    test('snapshots ten bounded bands across presets, JSON and copyWith', () {
      expect(kAudioEqFrequenciesHz, [31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]);
      for (final preset in AudioEqPreset.values) {
        final gains = AudioEqualizerConfig.gainsForPreset(preset);
        expect(gains, hasLength(10));
        expect(gains.every((db) => db >= -12 && db <= 12), isTrue);
        expect(() => gains[0] = 1, throwsUnsupportedError);
        expect(AudioEqPreset.fromStorage(preset.storageKey), preset);
      }
      final gains = <double>[21, -30, 0.05, double.nan, double.infinity];
      final eq = AudioEqualizerConfig.flat.copyWith(
        enabled: true, preset: AudioEqPreset.custom, bandGainsDb: gains,
      );
      gains[0] = 5;
      expect(eq.bandGainsDb, [12, -12, 0.05, 0, 0, 0, 0, 0, 0, 0]);
      final restored = AudioEqualizerConfig.fromJson(eq.toJson());
      expect(restored, eq);
      expect(restored.hashCode, eq.hashCode);
      expect(() => restored.bandGainsDb.clear(), throwsUnsupportedError);
      expect(eq.isEffective, isTrue);
      expect(eq.copyWith(enabled: false).isEffective, isFalse);
      expect(AudioEqualizerConfig.fromJson({
        'enabled': true,
        'bandGainsDb': [0.049, '3', 0, 0, 0, 0, 0, 0, 0, 0, 4],
      }).isEffective, isFalse);
    });
  });

  group('AudioPreferences', () {
    test('recovers malformed settings and normalizes volume on every entry point', () {
      expect(AudioPreferences.fromJson(12), AudioPreferences.defaults);
      expect(
        AudioPreferences.fromJson({
          'deviceName': ' ',
          'volumeMax': double.nan,
          'eq': <Object?>[],
          'channelLayout': false,
          'normalizeDownmix': 0,
          'pitchCorrectionEnabled': 'false',
          'deviceDelaysSeconds': <Object?>[],
        }),
        AudioPreferences.defaults,
      );
      expect(const AudioPreferences(volumeMax: 90).volumeMax, 100);
      expect(AudioPreferences.fromJson({'volumeMax': 151}).volumeMax, 150);
      expect(AudioPreferences.defaults.copyWith(volumeMax: 500).volumeMax, 200);
      expect(kSupportedVolumeMaxLimits, [100, 150, 200]);
      expect(kQuickAudioDelayPresetsSeconds, [0, -0.2, 0.2]);
      for (final layout in AudioChannelLayout.values) {
        expect(AudioChannelLayout.fromStorage(layout.mpvValue), layout);
      }
    });

    test('clamps stored delays and evicts least recently updated devices', () {
      final source = <String, double>{for (var i = 0; i < 64; i++) 'device$i': 0.5};
      final original = AudioPreferences.defaults.copyWith(deviceDelaysSeconds: source);
      source.clear();
      final updated = original.withDeviceDelay(' device0 ', -12)
          .withDeviceDelay('new', 14);
      expect(updated.deviceDelaysSeconds, hasLength(64));
      expect(updated.deviceDelaysSeconds.keys.first, 'device2');
      expect(updated.deviceDelaysSeconds.keys.last, 'new');
      expect(updated.delayForDevice('device0'), -10);
      expect(updated.delayForDevice('new'), 10);
      expect(updated.delayForDevice('device1'), 0);
      expect(original.delayForDevice('device1'), 0.5);
      expect(updated.withDeviceDelay('new', double.infinity), updated);
      expect(() => updated.deviceDelaysSeconds.clear(), throwsUnsupportedError);
    });

    test('loads an oversized delay map and snapshots JSON and nested EQ', () {
      final rawDelays = <Object?, Object?>{
        for (var i = 0; i < 70; i++) 'device$i': i - 35,
        'bad': double.nan, 'other': double.negativeInfinity, 777: 5, ' ': 0,
      };
      final model = AudioPreferences.fromJson({
        'deviceDelaysSeconds': rawDelays,
        'channelLayout': '7.1',
        'deviceName': 'wasapi/device',
        'volumeMax': 150,
        'nightNormalizeEnabled': true,
        'normalizeDownmix': false,
        'pitchCorrectionEnabled': false,
        'wasapiExclusiveEnabled': true,
        'spdifEnabled': true,
        'eq': {'enabled': true, 'preset': 'clear_vocal'},
      });
      rawDelays.clear();
      expect(model.deviceDelaysSeconds, hasLength(64));
      expect(model.deviceDelaysSeconds.keys.first, 'device6');
      expect(model.delayForDevice('device6'), -10);
      expect(model.delayForDevice('device69'), 10);
      final restored = AudioPreferences.fromJson(jsonDecode(jsonEncode(model.toJson())));
      expect(restored, model);
      expect(restored.hashCode, model.hashCode);
      expect(restored.channelLayout, AudioChannelLayout.surround71);
      expect(restored.eq.isEffective, isTrue);
    });
  });

  group('AudioPipelinePolicy', () {
    const dsp = AudioPreferences(
      deviceName: 'wasapi/device',
      volumeMax: 150,
      channelLayout: AudioChannelLayout.surround51,
      normalizeDownmix: false,
      nightNormalizeEnabled: true,
      wasapiExclusiveEnabled: true,
      eq: AudioEqualizerConfig(
        enabled: true,
        bandGainsDb: [1, 0, 0, 0, 0, 0, 0, 0, 0.01, -2],
      ),
    );

    test('S/PDIF remains enabled at either edge of the neutral speed window', () {
      const preferences = AudioPreferences(spdifEnabled: true);
      for (final rate in [0.999, 1.001]) {
        expect(AudioPipelinePolicy.resolve(
          preferences: preferences, playbackRate: rate,
        ).spdifBypassedBySpeed, isFalse, reason: '$rate');
      }
      expect(AudioPipelinePolicy.resolve(
        preferences: preferences, playbackRate: 0.998999,
      ).spdifBypassedBySpeed, isTrue);
    });

    test('invalid playback rates bypass requested S/PDIF', () {
      const preferences = AudioPreferences(spdifEnabled: true);
      for (final rate in [
        double.nan, double.infinity, double.negativeInfinity, 0.0, -1.0,
      ]) {
        final resolution = AudioPipelinePolicy.resolve(
          preferences: preferences,
          playbackRate: rate,
        );
        expect(resolution.spdifBypassedBySpeed, isTrue, reason: '$rate');
        expect(resolution.effectiveSpdif, isFalse, reason: '$rate');
        expect(resolution.mpvProperties['audio-spdif'], isEmpty, reason: '$rate');
      }
    });

    test('recognizes a WASAPI Initialize failure with an HRESULT only', () {
      expect(AudioPipelinePolicy.isExclusiveOrAudioInitError(
        prefix: 'ao/wasapi',
        message: 'IAudioClient::Initialize failed (0x88890008)',
        levelIndex: BackendLogLevel.error.index,
      ), isTrue);
    });

    test('detects the generic mpv audio driver initialization error', () {
      expect(AudioPipelinePolicy.isExclusiveOrAudioInitError(
        prefix: 'ao',
        message: "Error initializing audio driver 'wasapi'",
        levelIndex: BackendLogLevel.error.index,
      ), isTrue);
    });

    test('combines effective filters and explicitly clears them when disabled', () {
      const filters = 'lavfi=[dynaudnorm=f=150:g=15:p=0.9:m=10,'
          'equalizer=f=31:width_type=o:width=1.0:g=1.0,'
          'equalizer=f=16000:width_type=o:width=1.0:g=-2.0]';
      final result = AudioPipelinePolicy.resolve(preferences: dsp, playbackRate: 1.0);
      expect(result.mpvProperties, {
        'audio-device': 'wasapi/device',
        'volume-max': '150',
        'audio-normalize-downmix': 'no',
        'audio-pitch-correction': 'yes',
        'audio-channels': '5.1',
        'audio-exclusive': 'yes',
        'audio-spdif': '',
        'af': filters,
      });
      expect(result.effectiveEqActive, isTrue);
      expect(result.effectiveNightNormalize, isTrue);
      expect(() => result.mpvProperties.clear(), throwsUnsupportedError);
      expect(AudioPipelinePolicy.buildLavfiAudioFilter(
        nightNormalize: false, eq: AudioEqualizerConfig.flat,
      ), '');
    });

    test('bitstream bypasses only for speed and keeps DSP disabled until deselected', () {
      final bitstream = dsp.copyWith(spdifEnabled: true);
      AudioPipelineResolution resolve(double rate) =>
          AudioPipelinePolicy.resolve(preferences: bitstream, playbackRate: rate);

      final initial = resolve(1.0);
      final bypass = resolve(1.5);
      final restored = resolve(1.0);
      expect(initial.effectiveSpdif, isTrue);
      expect(initial.mpvProperties['audio-spdif'], kMpvAudioSpdifCodecs);
      expect(resolve(1.0005).effectiveSpdif, isTrue);
      expect(bypass.effectiveSpdif, isFalse);
      expect(bypass.spdifBypassedBySpeed, isTrue);
      expect(bypass.mpvProperties['audio-spdif'], '');
      for (final result in [initial, bypass, restored]) {
        expect(result.dspGrayedByBitstream, isTrue);
        expect(result.effectiveNightNormalize, isFalse);
        expect(result.effectiveEqActive, isFalse);
        expect(result.mpvProperties['af'], '');
      }
      expect(restored, initial);
      expect(restored.hashCode, initial.hashCode);
    });

    test('falls back from exclusive mode and detects audio initialization failures', () {
      final shared = AudioPipelinePolicy.resolve(
        preferences: dsp, playbackRate: 1.0, exclusiveFallbackActive: true,
      );
      expect(shared.effectiveExclusive, isFalse);
      expect(shared.mpvProperties['audio-exclusive'], 'no');

      bool detects(String prefix, String message, BackendLogLevel level) =>
          AudioPipelinePolicy.isExclusiveOrAudioInitError(
            prefix: prefix, message: message, levelIndex: level.index,
          );

      expect(detects('ao/wasapi', 'AUDCLNT_E_DEVICE_IN_USE', BackendLogLevel.warn), isTrue);
      expect(detects('ao', 'failed to initialize audio', BackendLogLevel.error), isTrue);
      expect(detects('ao/wasapi', 'exclusive mode failed', BackendLogLevel.error), isTrue);
      expect(detects('ao/wasapi', 'exclusive mode failed', BackendLogLevel.info), isFalse);
      expect(detects('vf', 'failed to initialize audio', BackendLogLevel.error), isFalse);
      expect(detects('ao', 'ao-reload', BackendLogLevel.warn), isFalse);
      expect(detects('ao/wasapi', 'exclusive mode enabled', BackendLogLevel.warn), isFalse);
    });
  });
}
