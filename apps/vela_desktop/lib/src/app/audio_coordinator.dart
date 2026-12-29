import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../config/index.dart';

/// Owns the desktop audio preferences and serializes their application to mpv.
final class AudioCoordinator {
  AudioCoordinator({
    required PlayerBackend playerBackend,
    File? file,
    Directory? directory,
    bool persistToDisk = true,
    this.onToast,
  }) : assert(file == null || directory == null),
       _backend = playerBackend,
       _file = !persistToDisk ? null : file ?? File(
         directory == null
             ? VelaDataDir.current().child(_fileName)
             : p.join(directory.path, _fileName),
       );

  static const _fileName = 'vela_audio.json';
  final PlayerBackend _backend;
  final File? _file;
  late final VersionedFileStore? _store = _file == null ? null : VersionedFileStore(
    fileName: _fileName,
    schemaVersion: AudioPreferences.currentSchemaVersion,
    file: _file,
  );
  final void Function(String message)? onToast;
  final _preferences = ValueNotifier(AudioPreferences.defaults);
  final _devices = ValueNotifier<List<AudioDeviceInfo>>(
    const [AudioDeviceInfo.autoDevice],
  );
  final _resolution = ValueNotifier(AudioPipelinePolicy.resolve(
    preferences: AudioPreferences.defaults,
    playbackRate: 1.0,
  ));
  final _delaySeconds = ValueNotifier(0.0);
  final _exclusiveFallback = ValueNotifier(false);
  final _appliedMpvProperties = <String, String>{};

  ValueListenable<AudioPreferences> get preferencesNotifier => _preferences;
  ValueListenable<List<AudioDeviceInfo>> get devicesNotifier => _devices;
  ValueListenable<AudioPipelineResolution> get resolutionNotifier => _resolution;
  ValueListenable<double> get delaySecondsNotifier => _delaySeconds;
  ValueListenable<bool> get exclusiveFallbackActiveNotifier => _exclusiveFallback;
  bool get isWasapiExclusiveActive => !_disposed && _backendReady &&
      _resolution.value.effectiveExclusive;
  bool get isSpdifActive => !_disposed && _backendReady &&
      _resolution.value.effectiveSpdif;
  String get configuredDeviceName => _preferences.value.deviceName;
  List<String> get currentDeviceNames => List<String>.unmodifiable(
    _devices.value.map((device) => device.name),
  );

  Future<void>? _pending;
  Future<void>? _load;
  bool _loaded = false;
  bool _backendReady = false;
  bool _disposed = false;
  bool _useDefaultAfterDisconnect = false;
  bool _bypassSpdifAfterDisconnect = false;
  bool _preserveFutureSchema = false;
  int _mediaGeneration = -1;
  int _delayRestoreGeneration = -1;
  int _exclusiveAttempt = 0;
  double _rate = 1.0;
  double _observedRate = 1.0;
  bool _rateUpdateQueued = false;

  Future<void> _serial(Future<void> Function() operation) {
    Future<void> run() async {
      if (!_disposed) await operation();
    }
    final next = _pending?.then((_) => run()) ?? Future<void>.microtask(run);
    final settled = next.then<void>((_) {}, onError: (Object _) {});
    _pending = settled;
    return next.whenComplete(() {
      if (identical(_pending, settled)) {
        _pending = null;
        _appliedVolume = null;
      }
    });
  }

  Future<void> load() {
    if (_loaded || _disposed) return Future<void>.value();
    return _load ??= _serial(() async {
      await _loadPreferences();
      _loaded = true;
    }).whenComplete(() => _load = null);
  }

  /// Re-reads audio preferences after a `.vela-profile` import and re-applies
  /// the resolved pipeline / delay when the backend is already ready.
  Future<void> reload() {
    if (_disposed) return Future<void>.value();
    return _serial(() async {
      if (_disposed) return;
      await _loadPreferences();
      _loaded = true;
      if (_backendReady) {
        await _applyPipeline();
        await _applyDelay();
      }
    });
  }

  Future<void> _loadPreferences() async {
    final store = _store;
    if (store == null) return;
    final saved = await store.read();
    if (_disposed || saved == null) return;
    // The shared store returns forward-compatible payloads. Audio preferences
    // also need the envelope version to leave unknown schemas intact.
    final EnvelopeDecodeResult envelope;
    try {
      envelope = decodeVersionedJsonEnvelope(
        await _file!.readAsString(),
        currentSchemaVersion: AudioPreferences.currentSchemaVersion,
      );
    } on FileSystemException {
      return;
    } on FormatException {
      return;
    }
    if (_disposed) return;
    _preserveFutureSchema = envelope.status == EnvelopeDecodeStatus.futureVersion;
    if (_preserveFutureSchema || !envelope.isUsable) return;
    _preferences.value = AudioPreferences.fromJson(envelope.payload);
    _publishDelay();
    _resolution.value = _resolve();
  }

  Future<void> applyOnBackendReady() {
    final loading = load();
    return _serial(() async {
      await loading;
      if (_disposed) return;
      _backendReady = true;
      _rate = _backend.currentState.rate;
      await _applyPipeline();
      await _clampCurrentVolume();
      await _applyDelay();
      await _refreshDevices();
    });
  }

  void advanceMediaGeneration(int generation) {
    if (generation > _mediaGeneration) _mediaGeneration = generation;
  }

  Future<void> onMediaOpened(int generation) {
    if (generation < _mediaGeneration || generation <= _delayRestoreGeneration) {
      return Future<void>.value();
    }
    advanceMediaGeneration(generation);
    _delayRestoreGeneration = generation;
    return _serial(() async {
      if (generation != _mediaGeneration) return;
      if (_useDefaultAfterDisconnect || _bypassSpdifAfterDisconnect || _exclusiveFallback.value) {
        await _applyPipeline();
      }
      // Reassert the effective device delay for each media.
      _appliedMpvProperties.remove('audio-delay');
      await _applyDelay();
    });
  }

  Future<void> refreshAudioDevices() => _serial(_refreshDevices);

  Future<void> _refreshDevices() async {
    if (!_backendReady || _disposed) return;
    String? raw;
    try {
      raw = await _backend.getEngineProperty('audio-device-list');
    } catch (_) {
      return;
    }
    if (_disposed || raw == null || raw.isEmpty) return;
    final devices = AudioDeviceInfo.parseMpvDeviceList(raw);
    if (!listEquals(devices, _devices.value)) _devices.value = devices;
  }

  Future<void> setAudioDevice(String deviceName) =>
      _change((p) => p.copyWith(deviceName: deviceName), retryDevice: true);

  Future<void> setVolumeMax(int volumeMax) =>
      _change((p) => p.copyWith(volumeMax: volumeMax), clampVolume: true);

  // Only overlapping writes can need a newer base than the playback stream.
  double? _appliedVolume;

  Future<void> setVolume(double volume) => _serial(() => _applyVolume(volume));

  Future<void> adjustVolume(double delta) => _serial(() async {
    if (!_backendReady || !delta.isFinite) return;
    final max = _preferences.value.volumeMax;
    final base = await _engineVolume() ?? _appliedVolume ?? _backend.currentState.volume;
    await _applyVolume(base.clamp(0.0, max) + delta);
  });

  Future<void> _applyVolume(double value) async {
    if (_disposed || !_backendReady || !value.isFinite) return;
    final target = value.clamp(0.0, _preferences.value.volumeMax).toDouble();
    await _backend.setVolume(target);
    if (!_disposed) _appliedVolume = target;
  }

  Future<void> toggleMute() => _serial(() async {
    if (_backendReady) await _backend.setMuted(!_backend.currentState.isMuted);
  });

  Future<void> setNightNormalize(bool enabled) =>
      _change((p) => p.copyWith(nightNormalizeEnabled: enabled));

  Future<void> setNormalizeDownmix(bool enabled) =>
      _change((p) => p.copyWith(normalizeDownmix: enabled));

  Future<void> setPitchCorrection(bool enabled) =>
      _change((p) => p.copyWith(pitchCorrectionEnabled: enabled));

  Future<void> setChannelLayout(AudioChannelLayout layout) =>
      _change((p) => p.copyWith(channelLayout: layout));

  Future<void> setWasapiExclusive(bool enabled) => _change(
    (p) => p.copyWith(wasapiExclusiveEnabled: enabled),
    retryExclusive: enabled,
  );

  Future<void> setSpdifEnabled(bool enabled) =>
      _change((p) => p.copyWith(spdifEnabled: enabled), retrySpdif: true);

  Future<void> setEqPreset(AudioEqPreset preset) => _change((p) => p.copyWith(
    eq: p.eq.copyWith(
      preset: preset,
      bandGainsDb: preset == AudioEqPreset.custom
          ? p.eq.bandGainsDb
          : AudioEqualizerConfig.gainsForPreset(preset),
    ),
  ));

  Future<void> setEqEnabled(bool enabled) =>
      _change((p) => p.copyWith(eq: p.eq.copyWith(enabled: enabled)));

  Future<void> setEqBandGain(int index, double db) {
    if (index < 0 || index >= kAudioEqFrequenciesHz.length || !db.isFinite) {
      return Future<void>.value();
    }
    return _change((p) {
      final gains = List<double>.of(p.eq.bandGainsDb)..[index] = db;
      return p.copyWith(eq: p.eq.copyWith(
        preset: AudioEqPreset.custom,
        bandGainsDb: gains,
      ));
    });
  }

  Future<void> setAudioDelay(double seconds) =>
      _change((p) => p.withDeviceDelay(p.deviceName, seconds));

  Future<void> adjustAudioDelay(double deltaSeconds) => _change((p) =>
      p.withDeviceDelay(p.deviceName, p.delayForDevice(p.deviceName) + deltaSeconds));

  Future<void> _change(
    AudioPreferences Function(AudioPreferences) update, {
    bool retryExclusive = false,
    bool retryDevice = false,
    bool retrySpdif = false,
    bool clampVolume = false,
  }) {
    final loading = load();
    return _serial(() async {
      await loading;
      if (_disposed) return;
      final previous = _preferences.value;
      final next = update(previous);
      if (previous.deviceName != next.deviceName ||
          previous.wasapiExclusiveEnabled != next.wasapiExclusiveEnabled ||
          (retryDevice && _useDefaultAfterDisconnect) ||
          (retryExclusive && _exclusiveFallback.value)) {
        _exclusiveAttempt++;
        _exclusiveFallback.value = false;
      }
      if (retryDevice) _useDefaultAfterDisconnect = false;
      if (retrySpdif) _bypassSpdifAfterDisconnect = false;
      _preferences.value = next;
      _publishDelay();
      await _applyPipeline();
      if (clampVolume) await _clampCurrentVolume();
      await _applyDelay();
      if (next != previous && !_preserveFutureSchema) {
        try {
          await _store?.write(next.toJson());
        } on FileSystemException {
          if (!_disposed) onToast?.call('无法保存音频设置');
        }
      }
    });
  }

  void _publishDelay() {
    final preferences = _preferences.value;
    _delaySeconds.value = preferences.delayForDevice(preferences.deviceName);
  }

  Future<void> _applyDelay() =>
      _tryProperty('audio-delay', (_useDefaultAfterDisconnect
          ? _preferences.value.delayForDevice('auto') : _delaySeconds.value).toString());

  AudioPipelineResolution _resolve() => AudioPipelinePolicy.resolve(
    preferences: _useDefaultAfterDisconnect || _bypassSpdifAfterDisconnect
        ? _preferences.value.copyWith(
            deviceName: _useDefaultAfterDisconnect ? 'auto' : null,
            spdifEnabled: _bypassSpdifAfterDisconnect ? false : null,
          )
        : _preferences.value,
    playbackRate: _rate,
    exclusiveFallbackActive: _exclusiveFallback.value,
  );

  Future<void> _applyPipeline({bool announceBitstream = false}) async {
    if (_disposed) return;
    var next = _resolve();
    final previous = _resolution.value;
    _resolution.value = next;
    if (!_backendReady) return;

    if (next.effectiveSpdif) await _tryProperty('af', '');
    for (final name in next.mpvProperties.keys) {
      if (_disposed) return;
      try {
        await _writeProperty(name, next.mpvProperties[name]!);
      } catch (_) {
        if (next.effectiveExclusive &&
            (name == 'audio-exclusive' || name == 'audio-device')) {
          await _fallBackToShared();
          if (_disposed) return;
          next = _resolve();
          if (name == 'audio-device') await _tryProperty(name, next.mpvProperties[name]!);
        }
      }
    }
    if (announceBitstream && !_disposed && previous.effectiveSpdif != next.effectiveSpdif) {
      onToast?.call(next.effectiveSpdif ? '已恢复源码直通' : '倍速播放已切换至 PCM');
    }
  }

  Future<double?> _engineVolume() async {
    try {
      final value = double.tryParse(await _backend.getEngineProperty('volume') ?? '');
      return value != null && value.isFinite ? value : null;
    } catch (_) {
      // Some backends only expose volume through the playback snapshot.
      return null;
    }
  }

  Future<void> _clampCurrentVolume() async {
    if (_disposed || !_backendReady) return;
    final limit = _preferences.value.volumeMax;
    final engineVolume = await _engineVolume();
    if (_disposed) return;
    final current = engineVolume ?? _appliedVolume ?? _backend.currentState.volume;
    if (current > limit) {
      await _applyVolume(limit.toDouble());
    } else if (engineVolume != null) {
      // Some engines already clamp while applying volume-max.
      _appliedVolume = engineVolume;
    }
  }

  Future<void> _tryProperty(String name, String value) async {
    try {
      await _writeProperty(name, value);
    } catch (_) {
      // An unsupported audio option must not block playback or later writes.
    }
  }

  Future<void> _writeProperty(String name, String value) async {
    if (!_backendReady || _disposed || _appliedMpvProperties[name] == value) return;
    await _backend.setEngineProperty(name, value);
    if (!_disposed) _appliedMpvProperties[name] = value;
  }

  void onPlaybackRateChanged(double rate) {
    if (_disposed) return;
    _observedRate = rate;
    if (_rateUpdateQueued) return;
    _rateUpdateQueued = true;
    unawaited(_serial(() async {
      _rateUpdateQueued = false;
      _rate = _observedRate;
      await _applyBitstreamRate();
    }));
  }

  /// Bypass bitstream before increasing speed and restore it after 1x is set.
  Future<void> setPlaybackRate(double rate) => _serial(() async {
    final previousRate = _rate;
    _rate = rate;
    final bypassing = _resolve().spdifBypassedBySpeed;
    try {
      if (bypassing) await _applyBitstreamRate();
      if (_disposed) return;
      await _backend.setRate(rate);
    } catch (_) {
      _rate = previousRate;
      await _applyBitstreamRate();
      rethrow;
    }
    if (!bypassing) await _applyBitstreamRate();
  });

  Future<void> _applyBitstreamRate() async {
    if (!_disposed && _resolve().effectiveSpdif != _resolution.value.effectiveSpdif) {
      await _applyPipeline(announceBitstream: true);
    }
  }

  bool handleBackendLog(BackendLogEntry entry) {
    if (_disposed || !_preferences.value.wasapiExclusiveEnabled ||
        !AudioPipelinePolicy.isExclusiveOrAudioInitError(
          prefix: entry.prefix,
          message: entry.message,
          levelIndex: entry.level.index,
        )) {
      return false;
    }
    final attempt = _exclusiveAttempt;
    unawaited(_serial(() async {
      if (attempt == _exclusiveAttempt) await _fallBackToShared();
    }));
    return true;
  }

  Future<bool> handleAudioOutputDisconnected({bool configuredDeviceLost = false}) async {
    var applied = false;
    await _serial(() async {
      if (!_backendReady) return;
      final exclusive = isWasapiExclusiveActive;
      final spdif = _preferences.value.spdifEnabled && !_bypassSpdifAfterDisconnect;
      final switchDevice = configuredDeviceLost && configuredDeviceName != 'auto' &&
          !_useDefaultAfterDisconnect;
      if (!exclusive && !spdif && !switchDevice) return;

      if (spdif) _bypassSpdifAfterDisconnect = true;
      if (switchDevice) _useDefaultAfterDisconnect = true;
      final shared = !exclusive || await _fallBackToShared(announce: false);
      final pcm = !spdif || await _writeSafeOutputProperty('audio-spdif', '');
      final defaultDevice = !switchDevice || await _writeSafeOutputProperty('audio-device', 'auto');
      if (_disposed) return;
      _resolution.value = _resolve();
      if (spdif) await _tryProperty('af', _resolve().mpvProperties['af']!);
      if (switchDevice) await _applyDelay();
      await _refreshDevices();
      for (final name in const ['audio-exclusive', 'audio-spdif', 'audio-device']) {
        _appliedMpvProperties.remove(name);
      }
      applied = !_disposed && shared && pcm && defaultDevice;
    });
    return applied;
  }

  Future<bool> _fallBackToShared({bool announce = true}) async {
    if (_disposed || !_preferences.value.wasapiExclusiveEnabled ||
        _exclusiveFallback.value) {
      return false;
    }
    _exclusiveFallback.value = true;
    _resolution.value = _resolve();
    final applied = await _writeSafeOutputProperty('audio-exclusive', 'no');
    if (!_disposed && announce) {
      onToast?.call(applied
          ? '独占音频不可用，已切换至共享模式'
          : '独占音频不可用，无法切换至共享模式');
    }
    return applied;
  }

  Future<bool> _writeSafeOutputProperty(String name, String value) async {
    _appliedMpvProperties.remove(name);
    await _tryProperty(name, value);
    if (!_disposed && _appliedMpvProperties[name] != value) {
      await _tryProperty(name, value);
    }
    return !_disposed && _appliedMpvProperties[name] == value;
  }

  Future<void> dispose() {
    if (!_disposed) {
      _disposed = true;
      _preferences.dispose();
      _devices.dispose();
      _resolution.dispose();
      _delaySeconds.dispose();
      _exclusiveFallback.dispose();
    }
    return _pending ?? Future<void>.value();
  }
}
