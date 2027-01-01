import 'dart:convert';

import 'package:meta/meta.dart';

import '../json_fields.dart';
import 'player_backend.dart';

const List<int> kAudioEqFrequenciesHz = <int>[
  31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000,
];
const List<int> kSupportedVolumeMaxLimits = <int>[100, 150, 200];
const List<double> kQuickAudioDelayPresetsSeconds = <double>[0.0, -0.2, 0.2];
const String kMpvAudioSpdifCodecs = 'ac3,eac3,dts,dts-hd,truehd';

enum AudioChannelLayout {
  autoSafe('auto-safe', '自动安全'),
  stereo('stereo', '立体声 2.0'),
  surround51('5.1', '5.1 环绕声'),
  surround71('7.1', '7.1 环绕声');

  const AudioChannelLayout(this.mpvValue, this.displayLabel);

  final String mpvValue;
  final String displayLabel;

  static AudioChannelLayout fromStorage(Object? raw) {
    for (final layout in values) {
      if (raw == layout.mpvValue) return layout;
    }
    return autoSafe;
  }
}

enum AudioEqPreset {
  flat('flat', '原声'),
  clearVocal('clear_vocal', '清晰人声'),
  bassBoost('bass_boost', '低音增强'),
  cinema('cinema', '影院'),
  custom('custom', '自定义');

  const AudioEqPreset(this.storageKey, this.displayLabel);

  final String storageKey;
  final String displayLabel;

  static AudioEqPreset fromStorage(Object? raw) {
    for (final preset in values) {
      if (raw == preset.storageKey) return preset;
    }
    return flat;
  }
}

@immutable
final class AudioDeviceInfo {
  const AudioDeviceInfo({required this.name, required this.description});

  static const AudioDeviceInfo autoDevice = AudioDeviceInfo(
    name: 'auto',
    description: '系统默认设备（自动）',
  );

  final String name;
  final String description;

  bool get isAuto => name == 'auto';

  /// Parses a JSON string or a decoded mpv audio-device-list array.
  static List<AudioDeviceInfo> parseMpvDeviceList(Object? raw) {
    if (raw is String) {
      try {
        raw = jsonDecode(raw);
      } on FormatException {
        return const [autoDevice];
      }
    }
    if (raw is! List<Object?>) return const [autoDevice];

    final devices = <AudioDeviceInfo>[autoDevice];
    final seenNames = <String>{autoDevice.name};
    for (final entry in raw.whereType<Map<Object?, Object?>>()) {
      final name = jsonString(entry['name'])?.trim();
      if (name == null || name.isEmpty || !seenNames.add(name)) continue;
      final description = jsonString(entry['description'])?.trim();
      devices.add(AudioDeviceInfo(
        name: name,
        description: description == null || description.isEmpty
            ? name
            : description,
      ));
    }
    return List<AudioDeviceInfo>.unmodifiable(devices);
  }

  @override
  bool operator ==(Object other) =>
      other is AudioDeviceInfo &&
      name == other.name &&
      description == other.description;

  @override
  int get hashCode => Object.hash(name, description);
}

@immutable
final class AudioEqualizerConfig {
  /// Pass an immutable ten-band list with gains in range when constructing directly.
  const AudioEqualizerConfig({
    this.enabled = false,
    this.preset = AudioEqPreset.flat,
    this.bandGainsDb = const <double>[0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
  });

  static const double minGainDb = -12.0;
  static const double maxGainDb = 12.0;
  static const AudioEqualizerConfig flat = AudioEqualizerConfig();
  static const double _minimumEffectiveGain = 0.05;

  final bool enabled;
  final AudioEqPreset preset;
  final List<double> bandGainsDb;

  static List<double> gainsForPreset(AudioEqPreset preset) =>
      List<double>.unmodifiable(switch (preset) {
        AudioEqPreset.flat || AudioEqPreset.custom => flat.bandGainsDb,
        AudioEqPreset.clearVocal => const <double>[-3, -2, -1, 0, 2, 4, 4, 2, 0, -1],
        AudioEqPreset.bassBoost => const <double>[6, 5, 4, 2, 0, 0, 0, 0, 0, 0],
        AudioEqPreset.cinema => const <double>[4, 3, 2, 0, -1, 0, 1, 2, 3, 2],
      });

  bool get isEffective =>
      enabled && bandGainsDb.any((db) => db.abs() >= _minimumEffectiveGain);

  Map<String, Object?> toJson() => {
    'enabled': enabled,
    'preset': preset.storageKey,
    'bandGainsDb': bandGainsDb,
  };

  factory AudioEqualizerConfig.fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return flat;
    final preset = AudioEqPreset.fromStorage(raw['preset']);
    final gains = raw['bandGainsDb'];
    return AudioEqualizerConfig(
      enabled: jsonBool(raw['enabled']) ?? false,
      preset: preset,
      bandGainsDb: gains is List<Object?>
          ? _normalizeGains(gains)
          : gainsForPreset(preset),
    );
  }

  AudioEqualizerConfig copyWith({
    bool? enabled,
    AudioEqPreset? preset,
    List<double>? bandGainsDb,
  }) => AudioEqualizerConfig(
    enabled: enabled ?? this.enabled,
    preset: preset ?? this.preset,
    bandGainsDb: _normalizeGains(bandGainsDb ?? this.bandGainsDb),
  );

  static List<double> _normalizeGains(List<Object?> gains) =>
      List<double>.unmodifiable([
        for (var index = 0; index < kAudioEqFrequenciesHz.length; index++)
          if (index < gains.length)
            jsonDouble(gains[index], minGainDb, maxGainDb) ?? 0.0
          else
            0.0,
      ]);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AudioEqualizerConfig &&
          enabled == other.enabled &&
          preset == other.preset &&
          bandGainsDb.length == other.bandGainsDb.length &&
          Iterable<int>.generate(bandGainsDb.length).every(
            (index) => bandGainsDb[index] == other.bandGainsDb[index],
          );

  @override
  int get hashCode => Object.hash(enabled, preset, Object.hashAll(bandGainsDb));
}

@immutable
final class AudioPreferences {
  /// Pass an immutable, normalized device delay map when constructing directly.
  const AudioPreferences({
    this.deviceName = 'auto',
    this._volumeMax = 100,
    this.nightNormalizeEnabled = false,
    this.normalizeDownmix = true,
    this.pitchCorrectionEnabled = true,
    this.channelLayout = AudioChannelLayout.autoSafe,
    this.wasapiExclusiveEnabled = false,
    this.spdifEnabled = false,
    this.eq = AudioEqualizerConfig.flat,
    this.deviceDelaysSeconds = const <String, double>{},
  });

  static const int currentSchemaVersion = 1;
  static const AudioPreferences defaults = AudioPreferences();
  static const int _maximumDelayDevices = 64;

  final String deviceName;
  final int _volumeMax;
  final bool nightNormalizeEnabled;
  final bool normalizeDownmix;
  final bool pitchCorrectionEnabled;
  final AudioChannelLayout channelLayout;
  final bool wasapiExclusiveEnabled;
  final bool spdifEnabled;
  final AudioEqualizerConfig eq;

  /// Delays in update order, oldest device first.
  final Map<String, double> deviceDelaysSeconds;

  int get volumeMax => _normalizeVolumeMax(_volumeMax);

  double delayForDevice(String deviceId) =>
      deviceDelaysSeconds[deviceId.trim()] ?? 0.0;

  AudioPreferences withDeviceDelay(String deviceId, double seconds) {
    final key = deviceId.trim();
    if (key.isEmpty || !seconds.isFinite) return this;
    final delays = Map<String, double>.of(deviceDelaysSeconds)
      ..remove(key)
      ..[key] = seconds;
    return copyWith(deviceDelaysSeconds: delays);
  }

  Map<String, Object?> toJson() => {
    'deviceName': deviceName,
    'volumeMax': volumeMax,
    'nightNormalizeEnabled': nightNormalizeEnabled,
    'normalizeDownmix': normalizeDownmix,
    'pitchCorrectionEnabled': pitchCorrectionEnabled,
    'channelLayout': channelLayout.mpvValue,
    'wasapiExclusiveEnabled': wasapiExclusiveEnabled,
    'spdifEnabled': spdifEnabled,
    'eq': eq.toJson(),
    'deviceDelaysSeconds': deviceDelaysSeconds,
  };

  factory AudioPreferences.fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return defaults;
    final delays = raw['deviceDelaysSeconds'];
    return AudioPreferences(
      deviceName: _normalizeDeviceName(jsonString(raw['deviceName']) ?? ''),
      volumeMax: _normalizeVolumeMax(
        jsonInt(raw['volumeMax']) ?? defaults.volumeMax,
      ),
      nightNormalizeEnabled: jsonBool(raw['nightNormalizeEnabled']) ?? false,
      normalizeDownmix: jsonBool(raw['normalizeDownmix']) ?? true,
      pitchCorrectionEnabled: jsonBool(raw['pitchCorrectionEnabled']) ?? true,
      channelLayout: AudioChannelLayout.fromStorage(raw['channelLayout']),
      wasapiExclusiveEnabled: jsonBool(raw['wasapiExclusiveEnabled']) ?? false,
      spdifEnabled: jsonBool(raw['spdifEnabled']) ?? false,
      eq: AudioEqualizerConfig.fromJson(raw['eq']),
      deviceDelaysSeconds: delays is Map<Object?, Object?>
          ? _normalizeDelays(delays)
          : const {},
    );
  }

  AudioPreferences copyWith({
    String? deviceName,
    int? volumeMax,
    bool? nightNormalizeEnabled,
    bool? normalizeDownmix,
    bool? pitchCorrectionEnabled,
    AudioChannelLayout? channelLayout,
    bool? wasapiExclusiveEnabled,
    bool? spdifEnabled,
    AudioEqualizerConfig? eq,
    Map<String, double>? deviceDelaysSeconds,
  }) => AudioPreferences(
    deviceName: _normalizeDeviceName(deviceName ?? this.deviceName),
    volumeMax: _normalizeVolumeMax(volumeMax ?? this.volumeMax),
    nightNormalizeEnabled: nightNormalizeEnabled ?? this.nightNormalizeEnabled,
    normalizeDownmix: normalizeDownmix ?? this.normalizeDownmix,
    pitchCorrectionEnabled: pitchCorrectionEnabled ?? this.pitchCorrectionEnabled,
    channelLayout: channelLayout ?? this.channelLayout,
    wasapiExclusiveEnabled: wasapiExclusiveEnabled ?? this.wasapiExclusiveEnabled,
    spdifEnabled: spdifEnabled ?? this.spdifEnabled,
    eq: (eq ?? this.eq).copyWith(),
    deviceDelaysSeconds: _normalizeDelays(
      deviceDelaysSeconds ?? this.deviceDelaysSeconds,
    ),
  );

  static String _normalizeDeviceName(String name) {
    final trimmed = name.trim();
    return trimmed.isEmpty ? AudioDeviceInfo.autoDevice.name : trimmed;
  }

  static int _normalizeVolumeMax(int value) {
    // Select the nearest supported limit, rounding halfway values upward.
    if (value < 125) return kSupportedVolumeMaxLimits[0];
    if (value < 175) return kSupportedVolumeMaxLimits[1];
    return kSupportedVolumeMaxLimits[2];
  }

  static Map<String, double> _normalizeDelays(Map<Object?, Object?> raw) {
    final delays = <String, double>{};
    for (final entry in raw.entries) {
      final key = jsonString(entry.key)?.trim();
      final seconds = jsonDouble(entry.value, -10.0, 10.0);
      if (key == null || key.isEmpty || seconds == null) continue;
      delays.remove(key);
      delays[key] = seconds;
      if (delays.length > _maximumDelayDevices) delays.remove(delays.keys.first);
    }
    return Map<String, double>.unmodifiable(delays);
  }

  // Changing update order changes which device will be evicted next.
  Iterable<(String, double)> get _orderedDelays =>
      deviceDelaysSeconds.entries.map((entry) => (entry.key, entry.value));

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! AudioPreferences ||
        deviceName != other.deviceName ||
        volumeMax != other.volumeMax ||
        nightNormalizeEnabled != other.nightNormalizeEnabled ||
        normalizeDownmix != other.normalizeDownmix ||
        pitchCorrectionEnabled != other.pitchCorrectionEnabled ||
        channelLayout != other.channelLayout ||
        wasapiExclusiveEnabled != other.wasapiExclusiveEnabled ||
        spdifEnabled != other.spdifEnabled ||
        eq != other.eq ||
        deviceDelaysSeconds.length != other.deviceDelaysSeconds.length) {
      return false;
    }
    final otherDelays = other._orderedDelays.iterator;
    return _orderedDelays.every(
      (entry) => otherDelays.moveNext() && entry == otherDelays.current,
    );
  }

  @override
  int get hashCode => Object.hash(
    deviceName, volumeMax, nightNormalizeEnabled, normalizeDownmix,
    pitchCorrectionEnabled, channelLayout, wasapiExclusiveEnabled, spdifEnabled,
    eq, Object.hashAll(_orderedDelays),
  );
}

@immutable
final class AudioPipelineResolution {
  /// Pass an immutable property map when constructing directly.
  const AudioPipelineResolution({
    required this.effectiveExclusive,
    required this.effectiveSpdif,
    required this.spdifBypassedBySpeed,
    required this.dspGrayedByBitstream,
    required this.effectiveNightNormalize,
    required this.effectiveEqActive,
    required this.mpvProperties,
  });

  final bool effectiveExclusive;
  final bool effectiveSpdif;
  final bool spdifBypassedBySpeed;
  final bool dspGrayedByBitstream;
  final bool effectiveNightNormalize;
  final bool effectiveEqActive;
  final Map<String, String> mpvProperties;

  @override
  bool operator ==(Object other) =>
      other is AudioPipelineResolution &&
      effectiveExclusive == other.effectiveExclusive &&
      effectiveSpdif == other.effectiveSpdif &&
      spdifBypassedBySpeed == other.spdifBypassedBySpeed &&
      dspGrayedByBitstream == other.dspGrayedByBitstream &&
      effectiveNightNormalize == other.effectiveNightNormalize &&
      effectiveEqActive == other.effectiveEqActive &&
      mpvProperties.length == other.mpvProperties.length &&
      mpvProperties.entries.every(
        (entry) => other.mpvProperties[entry.key] == entry.value,
      );

  @override
  int get hashCode => Object.hash(
    effectiveExclusive, effectiveSpdif, spdifBypassedBySpeed, dspGrayedByBitstream,
    effectiveNightNormalize, effectiveEqActive,
    Object.hashAllUnordered(
      mpvProperties.entries.map((entry) => Object.hash(entry.key, entry.value)),
    ),
  );
}

abstract final class AudioPipelinePolicy {
  static String buildLavfiAudioFilter({
    required bool nightNormalize,
    required AudioEqualizerConfig eq,
  }) {
    final filters = <String>[
      if (nightNormalize) 'dynaudnorm=f=150:g=15:p=0.9:m=10',
    ];
    if (eq.isEffective) {
      final bands = eq.bandGainsDb.take(kAudioEqFrequenciesHz.length);
      for (final (index, gain) in bands.indexed) {
        if (gain.abs() >= AudioEqualizerConfig._minimumEffectiveGain) {
          filters.add(
            'equalizer=f=${kAudioEqFrequenciesHz[index]}:width_type=o:width=1.0:g=$gain',
          );
        }
      }
    }
    return filters.isEmpty ? '' : 'lavfi=[${filters.join(',')}]';
  }

  static AudioPipelineResolution resolve({
    required AudioPreferences preferences,
    required double playbackRate,
    bool exclusiveFallbackActive = false,
  }) {
    final exclusive =
        preferences.wasapiExclusiveEnabled && !exclusiveFallbackActive;
    const speedTolerance = 0.001;
    final bypassSpdif = preferences.spdifEnabled &&
        (!playbackRate.isFinite ||
            playbackRate < 1.0 - speedTolerance ||
            playbackRate > 1.0 + speedTolerance);
    final spdif = preferences.spdifEnabled && !bypassSpdif;
    final nightNormalize =
        preferences.nightNormalizeEnabled && !preferences.spdifEnabled;
    final eqActive = preferences.eq.isEffective && !preferences.spdifEnabled;
    return AudioPipelineResolution(
      effectiveExclusive: exclusive,
      effectiveSpdif: spdif,
      spdifBypassedBySpeed: bypassSpdif,
      dspGrayedByBitstream: preferences.spdifEnabled,
      effectiveNightNormalize: nightNormalize,
      effectiveEqActive: eqActive,
      mpvProperties: Map<String, String>.unmodifiable({
        'audio-device': preferences.deviceName,
        'volume-max': preferences.volumeMax.toString(),
        'audio-normalize-downmix': _mpvBool(preferences.normalizeDownmix),
        'audio-pitch-correction': _mpvBool(preferences.pitchCorrectionEnabled),
        'audio-channels': preferences.channelLayout.mpvValue,
        'audio-exclusive': _mpvBool(exclusive),
        'audio-spdif': spdif ? kMpvAudioSpdifCodecs : '',
        'af': buildLavfiAudioFilter(
          nightNormalize: nightNormalize,
          eq: eqActive ? preferences.eq : AudioEqualizerConfig.flat,
        ),
      }),
    );
  }

  static String _mpvBool(bool enabled) => enabled ? 'yes' : 'no';

  static final RegExp _audioInitFailure = RegExp(
    r'audclnt_e_|\bdevice (?:is )?in use\b|\bunsupported (?:audio )?format\b|'
    r'\bcould not open\b|\bfailed to (?:initialize|init|open) (?:the )?audio\b|'
    r'\biaudioclient[23]?::initialize\s+failed\b|\berror initializing audio driver\b|'
    r'\bexclusive\b.*\b(?:failed|error|unsupported|unavailable|denied)\b|'
    r'\b(?:failed|error)\b.*\bexclusive\b',
  );

  static bool isExclusiveOrAudioInitError({
    required String prefix,
    required String message,
    required int levelIndex,
  }) {
    if (levelIndex < BackendLogLevel.warn.index) return false;
    final source = prefix.trim().toLowerCase();
    if (source != 'ao' && source != 'ao/wasapi') return false;
    return _audioInitFailure.hasMatch(message.toLowerCase());
  }
}
