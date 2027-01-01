import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/audio_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/playback/libmpv_plan_b_player_backend.dart';
import 'package:vela_desktop/src/playback/libmpv_thumbnail_worker.dart';

import 'control_center_ui_test.dart' show
    ControlCenterFakeDanmakuPipeline, ControlCenterFakeMediaProvider,
    ControlCenterFakePlayerBackend, ControlCenterFakeQualityEngine,
    ControlCenterFakeSurfaceHost, kTestRuntimeConfig;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AudioCoordinator', () {
    late _AudioBackend backend;
    late AudioCoordinator audio;
    late List<String> toasts;

    setUp(() async {
      backend = _AudioBackend();
      toasts = [];
      audio = AudioCoordinator(
        playerBackend: backend, persistToDisk: false, onToast: toasts.add,
      );
      await audio.applyOnBackendReady();
      backend.writes.clear();
    });

    tearDown(() async {
      await audio.dispose();
      await backend.dispose();
    });

    test('refreshes devices and restores the selected device delay on open', () async {
      expect(audio.devicesNotifier.value.map((device) => device.name), ['auto', 'wasapi/A']);
      await audio.setAudioDelay(0.2);
      await audio.setAudioDevice('wasapi/A');
      expect(audio.delaySecondsNotifier.value, 0);
      expect(backend.properties['audio-delay'], '0.0');
      await audio.adjustAudioDelay(-0.4);
      await audio.setAudioDevice('auto');
      expect(backend.properties['audio-delay'], '0.2');
      backend.writes.clear();
      await audio.onMediaOpened(8);
      expect(backend.writes, [('audio-delay', '0.2')]);
      await audio.setAudioDevice('wasapi/A');
      expect(audio.delaySecondsNotifier.value, -0.4);
      expect(backend.properties['audio-delay'], '-0.4');
    });

    test('queued media restores discard older and duplicate generations', () async {
      await audio.setAudioDelay(0.2);
      backend.writes.clear();
      await Future.wait([
        audio.onMediaOpened(9), audio.onMediaOpened(11), audio.onMediaOpened(10),
      ]);
      await audio.onMediaOpened(11);
      expect(backend.writes, [('audio-delay', '0.2')]);
    });

    test('reduces an amplified volume when lowering the configured cap', () async {
      await audio.setVolumeMax(200);
      await audio.setVolume(185);
      await audio.setVolumeMax(150);
      expect(backend.writes.where((write) => write.$1.startsWith('volume')), [
        ('volume-max', '200'), ('volume', '185.0'),
        ('volume-max', '150'), ('volume', '150.0'),
      ]);
    });

    test('lowering the cap clamps the engine volume before its state event', () async {
      await audio.setVolumeMax(200);
      backend.delayVolumeState = true;
      await audio.setVolume(185);
      expect(backend.currentState.volume, 100);
      await audio.setVolumeMax(150);
      expect(backend.properties['volume'], '150.0');
    });

    test('installs a single DSP chain and bypasses bitstream once per rate edge', () async {
      await audio.setNightNormalize(true);
      await audio.setEqPreset(AudioEqPreset.clearVocal);
      await audio.setEqEnabled(true);
      expect(backend.properties['af'], allOf(contains('dynaudnorm'), contains('equalizer')));
      await audio.setEqBandGain(0, 18);
      expect(audio.preferencesNotifier.value.eq.preset, AudioEqPreset.custom);
      expect(audio.preferencesNotifier.value.eq.bandGainsDb.first, 12);
      await audio.setSpdifEnabled(true);
      expect(backend.properties['af'], '');
      backend.writes.clear();
      audio.onPlaybackRateChanged(1.25);
      audio.onPlaybackRateChanged(1.5);
      audio.onPlaybackRateChanged(1.5);
      await audio.refreshAudioDevices();
      expect(audio.resolutionNotifier.value.spdifBypassedBySpeed, isTrue);
      audio.onPlaybackRateChanged(1.0);
      await audio.refreshAudioDevices();
      expect(backend.writes, [('audio-spdif', ''), ('audio-spdif', kMpvAudioSpdifCodecs)]);
      expect(toasts, hasLength(2));
    });

    test('WASAPI log fails open once and permits another device to retry', () async {
      await audio.setWasapiExclusive(true);
      expect(audio.handleBackendLog(_aoLog('ao-reload')), isFalse);
      expect(audio.handleBackendLog(_aoLog('Device is in use')), isTrue);
      expect(audio.handleBackendLog(_aoLog('Device is in use')), isTrue);
      await audio.refreshAudioDevices();
      expect(audio.exclusiveFallbackActiveNotifier.value, isTrue);
      expect(audio.resolutionNotifier.value.effectiveExclusive, isFalse);
      expect(backend.properties['audio-exclusive'], 'no');
      expect(toasts, hasLength(1));
      await audio.setAudioDevice('wasapi/A');
      expect(audio.exclusiveFallbackActiveNotifier.value, isFalse);
      expect(backend.properties['audio-exclusive'], 'yes');
    });

    test('a rejected exclusive command forces shared mode and a toast', () async {
      backend.beforeWrite = (name, value) async {
        if (name == 'audio-exclusive' && value == 'yes') throw StateError('WASAPI rejected');
      };
      await audio.setWasapiExclusive(true);
      expect(backend.properties['audio-exclusive'], 'no');
      expect(audio.exclusiveFallbackActiveNotifier.value, isTrue);
      expect(toasts, hasLength(1));
    });

    test('failed device switch retries the requested device in shared mode', () async {
      await audio.setWasapiExclusive(true);
      backend.beforeWrite = (name, value) async {
        if (name == 'audio-device' && backend.properties['audio-exclusive'] == 'yes') {
          throw StateError('New device rejected while exclusive');
        }
      };
      await audio.setAudioDevice('wasapi/A');
      expect(backend.properties['audio-exclusive'], 'no');
      expect(backend.properties['audio-device'], 'wasapi/A');
      expect(audio.resolutionNotifier.value.effectiveExclusive, isFalse);
      expect(toasts, hasLength(1));
    });

    test('an error queued for the previous device cannot downgrade the new device', () async {
      await audio.setWasapiExclusive(true);
      final started = Completer<void>();
      final release = Completer<void>();
      backend.beforeWrite = (name, value) async {
        if (name == 'af') {
          started.complete();
          await release.future;
        }
      };
      final busy = audio.setNightNormalize(true);
      await started.future;
      final switching = audio.setAudioDevice('wasapi/A');
      expect(audio.handleBackendLog(_aoLog('Device is in use')), isTrue);
      release.complete();
      await Future.wait([busy, switching]);
      await audio.refreshAudioDevices();
      expect(audio.exclusiveFallbackActiveNotifier.value, isFalse);
      expect(backend.properties['audio-exclusive'], 'yes');
      expect(toasts, isEmpty);
    });

    test('log fallback retries a transient rejection of shared mode', () async {
      await audio.setWasapiExclusive(true);
      var sharedAttempts = 0;
      backend.beforeWrite = (name, value) async {
        if (name == 'audio-exclusive' && value == 'no' && ++sharedAttempts == 1) {
          throw StateError('Transient shared mode rejection');
        }
      };
      expect(audio.handleBackendLog(_aoLog('Device is in use')), isTrue);
      await audio.refreshAudioDevices();
      expect(backend.properties['audio-exclusive'], 'no');
      expect(sharedAttempts, 2);
      expect(toasts, hasLength(1));
    });

    test('dispose waits for a dispatched write and cancels later writes', () async {
      final started = Completer<void>();
      final release = Completer<void>();
      backend.beforeWrite = (name, value) async {
        if (name == 'af') {
          started.complete();
          await release.future;
        }
      };
      final changing = audio.setNightNormalize(true);
      await started.future;
      final queued = audio.setAudioDevice('wasapi/A');
      var disposed = false;
      final disposing = audio.dispose().then((_) => disposed = true);
      await pumpEventQueue();
      expect(disposed, isFalse);
      release.complete();
      await Future.wait([changing, queued, disposing]);
      expect(backend.writes, hasLength(1));
      expect(backend.properties['af'], contains('dynaudnorm'));
      expect(backend.properties['audio-device'], 'auto');
    });
  });

  test('persists the latest 64 device delays and archives broken preferences', () async {
    final directory = await Directory.systemTemp.createTemp('vela_audio_');
    addTearDown(() => directory.delete(recursive: true));
    final file = File(p.join(directory.path, 'vela_audio.json'));
    await file.writeAsString('{broken');
    final backend = _AudioBackend();
    addTearDown(backend.dispose);
    final audio = AudioCoordinator(playerBackend: backend, directory: directory);
    addTearDown(audio.dispose);
    await audio.load();
    expect(audio.preferencesNotifier.value, AudioPreferences.defaults);
    expect(await File('${file.path}.corrupt.bak').readAsString(), '{broken');
    for (var index = 0; index < 64; index++) {
      await audio.setAudioDevice('wasapi/$index');
      await audio.setAudioDelay(0.1);
    }
    await audio.setAudioDevice('wasapi/0');
    await audio.setAudioDelay(0.2);
    await audio.setAudioDevice('wasapi/64');
    await audio.setAudioDelay(1);
    await audio.setAudioDevice('wasapi/0');
    final reloaded = AudioCoordinator(playerBackend: backend, file: file);
    addTearDown(reloaded.dispose);
    await reloaded.applyOnBackendReady();
    final saved = reloaded.preferencesNotifier.value;
    expect(saved.deviceDelaysSeconds, hasLength(64));
    expect(saved.deviceDelaysSeconds, isNot(contains('wasapi/1')));
    expect(reloaded.delaySecondsNotifier.value, 0.2);
    expect(backend.properties['audio-delay'], '0.2');
    expect(jsonDecode(await file.readAsString())['schemaVersion'], 1);

    await file.writeAsString('{"schemaVersion":99,"payload":{"volumeMax":200}}');
    final futureSchema = AudioCoordinator(playerBackend: backend, file: file);
    addTearDown(futureSchema.dispose);
    await futureSchema.load();
    expect(futureSchema.preferencesNotifier.value, AudioPreferences.defaults);
  });

  test('Plan B sends a volume of 185 with a confirmed 200 cap', () async {
    final backend = _MpvVolumeBackend();
    addTearDown(backend.dispose);
    await backend.setEngineProperty('volume-max', '200');
    await backend.setVolume(185);
    expect(backend.properties['volume'], '185.0');
    await backend.setEngineProperty('volume-max', '150');
    await backend.setVolume(185);
    expect(backend.properties['volume'], '150.0');
  });

  testWidgets('idle audio queue can warm up in a different async zone', (tester) async {
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    final backend = _AudioBackend();
    final audio = AudioCoordinator(playerBackend: backend, persistToDisk: false);
    Future<bool> warmUp() async {
      await Future<void>.value();
      await audio.load();
      await audio.applyOnBackendReady();
      await audio.dispose();
      await backend.dispose();
      return true;
    }
    final ready = await tester.runAsync(() => warmUp().timeout(
      const Duration(milliseconds: 250), onTimeout: () => false,
    ));
    expect(ready, isTrue);
  });

  group('recent cover', () {
    final black = Uint8List(320 * 180 * 4);
    final bright = Uint8List(320 * 180 * 4)..fillRange(0, 320 * 180 * 4, 220);

    test('saves a bright retry after black and failed decodes', () {
      final attempts = <int>[];
      final saves = <int>[];
      final captured = LibmpvThumbnailFrameDecoder.captureCover(
        Duration.zero,
        decode: (ms) {
          attempts.add(ms);
          return switch (ms) { 0 => black, 15000 => bright, _ => null };
        },
        save: () { saves.add(attempts.last); return true; },
      );
      expect(captured, isTrue);
      expect(attempts, [0, 5000, 15000]);
      expect(saves.last, 15000);
    });

    test('all-black cover saves the first frame and deduplicates seek milliseconds', () {
      final attempts = <int>[];
      final saves = <int>[];
      final captured = LibmpvThumbnailFrameDecoder.captureCover(
        const Duration(microseconds: 100),
        mediaDuration: const Duration(microseconds: 300),
        decode: (ms) { attempts.add(ms); return black; },
        save: () { saves.add(attempts.last); return true; },
      );
      expect(captured, isTrue);
      expect(attempts, [0]);
      expect(saves, [0]);
    });
  });

  group('controller audio and sleep lifecycle', () {
    late _AudioBackend backend;
    late _RecordingPipeline pipeline;
    late _ProgressStore history;
    late VelaPlayerController controller;
    late List<String> events;

    setUp(() async {
      events = [];
      backend = _AudioBackend(events: events);
      pipeline = _RecordingPipeline(events);
      history = _ProgressStore();
      final provider = ControlCenterFakeMediaProvider();
      controller = VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig,
        playerBackend: backend,
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: pipeline,
        mediaProvider: provider,
        identityResolver: provider,
        historyStore: history,
        onRequestAppExit: () async { events.add('exit'); },
        onRequestSystemSleep: () async { events.add('sleep'); },
      );
      await controller.initialize();
      await controller.openMediaItem(_episode);
      await pumpEventQueue();
      backend.writes.clear();
    });

    tearDown(() async {
      controller.dispose();
      await pumpEventQueue();
    });

    test('audio updates publish without a controller tree rebuild', () async {
      var wholeTreeUpdates = 0;
      controller.addListener(() => wholeTreeUpdates++);
      await controller.audioCoordinator.setWasapiExclusive(true);
      await controller.adjustAudioDelay(0.3);
      await controller.setVolume(75);
      await controller.toggleMute();
      backend.logs.add(_aoLog('Device is in use'));
      await pumpEventQueue();
      expect(controller.playbackPositionListenable.value.volume, 75);
      expect(controller.playbackPositionListenable.value.isMuted, isTrue);
      expect(controller.audioDelaySecondsListenable.value, 0.3);
      expect(controller.audioCoordinator.exclusiveFallbackActiveNotifier.value, isTrue);
      expect(wholeTreeUpdates, 0);
    });

    test('quality slot switches never write an audio output option or reload command', () async {
      await controller.audioCoordinator.setWasapiExclusive(true);
      backend.writes.clear();
      await controller.switchQualitySlot(1);
      await controller.switchQualitySlot(0);
      await pumpEventQueue();
      expect(controller.activeSlot, 0);
      expect(backend.writes.map((write) => write.$1),
          isNot(contains(anyOf('ao', 'audio-exclusive', 'audio-device', 'ao-reload'))));
      expect(backend.commands, isNot(contains(contains('ao-reload'))));
    });

    test('speed commands disable bitstream before applying non-unit speed', () async {
      await controller.audioCoordinator.setSpdifEnabled(true);
      backend.writes.clear();
      await controller.setRate(1.5);
      await controller.audioCoordinator.refreshAudioDevices();
      await controller.setRate(1.0);
      await controller.audioCoordinator.refreshAudioDevices();
      expect(backend.writes, [
        ('audio-spdif', ''), ('speed', '1.5'),
        ('speed', '1.0'), ('audio-spdif', kMpvAudioSpdifCodecs),
      ]);
    });

    for (final action in [SleepTimerAction.quitApp, SleepTimerAction.systemSleep]) {
      test('$action suppresses auto-next, saves progress and releases once', () async {
        expect(controller.autoNextEnabled, isTrue);
        await controller.setSleepTimerAction(action);
        expect(controller.autoNextEnabled, isFalse);
        backend.completeEpisode();
        backend.completeEpisode();
        await pumpEventQueue();
        expect(events, ['stop', 'danmaku-dispose', 'backend-dispose',
          action == SleepTimerAction.quitApp ? 'exit' : 'sleep']);
        expect(history.findByLocator(_episode.locator)?.lastPosition, const Duration(seconds: 24));
        expect(controller.sleepTimerNotifier.value, SleepTimerAction.off);
        expect(controller.autoNextEnabled, isFalse);
      });
    }

    test('manual off, opening another episode, and closing media cancel the timer', () async {
      await controller.setSleepTimerAction(SleepTimerAction.quitApp);
      await controller.setSleepTimerAction(SleepTimerAction.off);
      backend.completeEpisode();
      await pumpEventQueue();
      expect(controller.autoNextEnabled, isTrue);
      expect(events, isEmpty);
      await controller.setSleepTimerAction(SleepTimerAction.systemSleep);
      await controller.openMediaItem(_nextEpisode);
      expect(controller.sleepTimerNotifier.value, SleepTimerAction.off);
      await controller.setSleepTimerAction(SleepTimerAction.quitApp);
      await controller.closeCurrentMedia();
      expect(controller.sleepTimerNotifier.value, SleepTimerAction.off);
      expect(events, ['stop']);
    });

    test('switching sleep action while saving completion runs only the new action', () async {
      final saved = Completer<void>();
      history.delayNextSave = saved.future;
      await controller.setSleepTimerAction(SleepTimerAction.quitApp);
      backend.completeEpisode();
      await pumpEventQueue();
      expect(events, isEmpty);
      await controller.setSleepTimerAction(SleepTimerAction.systemSleep);
      saved.complete();
      await pumpEventQueue();
      expect(events, ['stop', 'danmaku-dispose', 'backend-dispose', 'sleep']);
    });

    test('manual off while saving completion cancels the pending action', () async {
      final saved = Completer<void>();
      history.delayNextSave = saved.future;
      await controller.setSleepTimerAction(SleepTimerAction.quitApp);
      backend.completeEpisode();
      await pumpEventQueue();
      await controller.setSleepTimerAction(SleepTimerAction.off);
      saved.complete();
      await pumpEventQueue();
      expect(events, isEmpty);
      expect(controller.autoNextEnabled, isTrue);
    });

    test('closing media invalidates an audio delay restore queued by an open', () async {
      final started = Completer<void>();
      final release = Completer<void>();
      backend.beforeWrite = (name, value) async {
        if (name == 'af') {
          started.complete();
          await release.future;
        }
      };
      final changing = controller.audioCoordinator.setNightNormalize(true);
      await started.future;
      final opening = controller.openMediaItem(_nextEpisode);
      await pumpEventQueue();
      expect(backend.writes, contains(('sub-delay', '0')));
      final closing = controller.closeCurrentMedia();
      release.complete();
      await Future.wait([changing, opening, closing]);
      expect(backend.writes.map((write) => write.$1), isNot(contains('audio-delay')));
    });

    test('a stop failure still releases the pipeline and backend', () async {
      backend.stopError = StateError('Stop failed');
      await controller.setSleepTimerAction(SleepTimerAction.quitApp);
      backend.completeEpisode();
      await pumpEventQueue();
      expect(events, ['stop', 'danmaku-dispose', 'backend-dispose']);
    });
  });
}

const _episode = MediaItem(
  id: 'ep-1', providerId: 'fake', kind: MediaSourceKind.localFile,
  displayTitle: 'Series 01', locator: 'Series 01.mkv',
);
const _nextEpisode = MediaItem(
  id: 'ep-2', providerId: 'fake', kind: MediaSourceKind.localFile,
  displayTitle: 'Series 02', locator: 'Series 02.mkv',
);

BackendLogEntry _aoLog(String text) => BackendLogEntry(
  level: BackendLogLevel.error, prefix: 'ao/wasapi', message: text,
  timestamp: DateTime.now(),
);

class _AudioBackend extends ControlCenterFakePlayerBackend {
  _AudioBackend({this.events});

  final List<String>? events;
  final writes = <(String, String)>[];
  final commands = <List<String>>[];
  final properties = <String, String>{};
  final logs = StreamController<BackendLogEntry>.broadcast();
  final states = StreamController<PlaybackState>.broadcast();
  Future<void> Function(String, String)? beforeWrite;
  Object? stopError;
  bool delayVolumeState = false;
  PlaybackState _state = const PlaybackState(status: PlaybackStatus.idle);

  @override
  PlaybackState get currentState => _state;

  @override
  Stream<PlaybackState> get stateStream => states.stream;

  @override
  Stream<BackendLogEntry> get logStream => logs.stream;

  void _emit(PlaybackState state) {
    _state = state;
    states.add(state);
  }

  void completeEpisode() => _emit(_state.copyWith(
    status: PlaybackStatus.completed,
    position: const Duration(seconds: 24),
  ));

  @override
  Future<void> open(MediaOpenRequest request) async => _emit(_state.copyWith(
    status: PlaybackStatus.playing, currentUri: request.uri,
    position: const Duration(milliseconds: 40), duration: const Duration(seconds: 24),
    tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
  ));

  @override
  Future<void> setEngineProperty(String name, String value) async {
    await beforeWrite?.call(name, value);
    writes.add((name, value));
    properties[name] = value;
  }

  @override
  Future<String?> getEngineProperty(String name) async => switch (name) {
    'audio-device-list' => '[{"name":"wasapi/A","description":"Speakers"}]',
    _ => properties[name],
  };

  @override
  Future<void> sendEngineCommand(List<String> command) async => commands.add(command);

  @override
  Future<void> setVolume(double volume) async {
    writes.add(('volume', '$volume'));
    properties['volume'] = '$volume';
    if (!delayVolumeState) _emit(_state.copyWith(volume: volume));
  }

  @override
  Future<void> setMuted(bool muted) async => _emit(_state.copyWith(isMuted: muted));

  @override
  Future<void> setRate(double rate) async {
    writes.add(('speed', '$rate'));
    _emit(_state.copyWith(rate: rate));
  }

  @override
  Future<void> stop() async {
    events?.add('stop');
    if (stopError case final error?) throw error;
    _emit(const PlaybackState(status: PlaybackStatus.idle));
  }

  @override
  Future<void> dispose() async {
    events?.add('backend-dispose');
    await states.close();
    await logs.close();
    await super.dispose();
  }
}

class _MpvVolumeBackend extends LibmpvPlanBPlayerBackend {
  _MpvVolumeBackend() : super(surfaceHost: ControlCenterFakeSurfaceHost());

  final properties = <String, String>{};

  @override
  Future<void> writeMpvProperty(String name, String value) async => properties[name] = value;

  @override
  Future<String?> getEngineProperty(String name) async => properties[name];
}

class _RecordingPipeline extends ControlCenterFakeDanmakuPipeline {
  _RecordingPipeline(this.events);

  final List<String> events;

  @override
  Future<void> dispose() async {
    events.add('danmaku-dispose');
    await super.dispose();
  }
}

class _ProgressStore extends LocalWatchHistoryStore {
  _ProgressStore() : super(persistToDisk: false);

  Future<void>? delayNextSave;

  @override
  Future<void> upsert(RecentWatchEntry entry) async {
    final delay = delayNextSave;
    delayNextSave = null;
    await super.upsert(entry);
    await delay;
  }
}
