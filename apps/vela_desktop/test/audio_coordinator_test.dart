import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/app/audio_coordinator.dart';

import 'control_center_ui_test.dart' show ControlCenterFakePlayerBackend;

void main() {
  late _Backend backend;
  late AudioCoordinator audio;

  setUp(() async {
    backend = _Backend();
    audio = AudioCoordinator(playerBackend: backend, persistToDisk: false);
    await audio.applyOnBackendReady();
  });

  tearDown(() async {
    await audio.dispose();
    await backend.dispose();
  });

  test('disconnect keeps runtime PCM, shared and auto through speed changes and reopen', () async {
    await audio.setAudioDevice('wasapi/A');
    await audio.setWasapiExclusive(true);
    await audio.setSpdifEnabled(true);
    final configured = audio.preferencesNotifier.value;
    backend.deviceList = '[]';
    backend.writes.clear();
    expect(await audio.handleAudioOutputDisconnected(configuredDeviceLost: true), isTrue);
    expect(backend.writes, [
      ('audio-exclusive', 'no'), ('audio-spdif', ''), ('audio-device', 'auto'),
    ]);
    expect(audio.preferencesNotifier.value, configured);
    expect(audio.currentDeviceNames, ['auto']);
    expect(audio.isWasapiExclusiveActive, isFalse);
    expect(audio.isSpdifActive, isFalse);
    await audio.setPlaybackRate(1.5);
    await audio.setPlaybackRate(1.0);
    await audio.onMediaOpened(1);
    await audio.setNormalizeDownmix(true);
    expect(backend.properties['audio-device'], 'auto');
    expect(backend.properties['audio-exclusive'], 'no');
    expect(backend.properties['audio-spdif'], '');
    expect(backend.writes.where((write) => write == ('audio-device', 'auto')), hasLength(2));
    expect(audio.preferencesNotifier.value.deviceName, 'wasapi/A');

    backend.deviceList = _deviceA;
    await audio.refreshAudioDevices();
    await audio.setAudioDevice('wasapi/A');
    await audio.setWasapiExclusive(true);
    await audio.setSpdifEnabled(true);
    expect(backend.properties['audio-device'], 'wasapi/A');
    expect(audio.isWasapiExclusiveActive, isTrue);
    expect(audio.isSpdifActive, isTrue);
  });

  test('transient exclusive write failure retries before switching outputs', () async {
    await audio.setAudioDevice('wasapi/A');
    await audio.setWasapiExclusive(true);
    backend.failSharedOnce = true;
    backend.writes.clear();
    expect(await audio.handleAudioOutputDisconnected(configuredDeviceLost: true), isTrue);
    expect(backend.writes, [
      ('audio-exclusive', 'no'), ('audio-exclusive', 'no'), ('audio-device', 'auto'),
    ]);
    expect(backend.properties['audio-exclusive'], 'no');
    expect(backend.properties['audio-device'], 'auto');
  });

  test('shared PCM on the default device requires no output writes', () async {
    backend.writes.clear();
    expect(await audio.handleAudioOutputDisconnected(), isFalse);
    expect(backend.writes, isEmpty);
  });
}

const _deviceA = '[{"name":"wasapi/A","description":"USB"}]';

class _Backend extends ControlCenterFakePlayerBackend {
  final writes = <(String, String)>[];
  final properties = <String, String>{};
  String deviceList = _deviceA;
  bool failSharedOnce = false;

  @override
  Future<String?> getEngineProperty(String name) async =>
      name == 'audio-device-list' ? deviceList : properties[name];

  @override
  Future<void> setEngineProperty(String name, String value) async {
    writes.add((name, value));
    if (name == 'audio-exclusive' && value == 'no' && failSharedOnce) {
      failSharedOnce = false;
      throw StateError('transient shared mode rejection');
    }
    properties[name] = value;
  }
}
