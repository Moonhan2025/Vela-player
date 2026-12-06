import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/audio_coordinator.dart';
import 'package:vela_desktop/src/app/system_watch_aids_coordinator.dart';
import 'package:vela_desktop/src/platform/win32_system_events.dart';
import 'package:vela_desktop/src/platform/win32_wake_lock.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

import 'control_center_ui_test.dart' show ControlCenterFakePlayerBackend;

const _tick = Duration(milliseconds: 500);

void main() {
  late _Backend backend;
  late _Probe probe;
  late List<VelaToastMessage> toasts;
  late PlaybackPreferences preferences;
  late SystemWatchAidsCoordinator aids;
  late DateTime now;
  late bool playing;

  setUp(() {
    backend = _Backend();
    probe = _Probe();
    toasts = [];
    preferences = PlaybackPreferences.defaults;
    now = DateTime.utc(2026);
    playing = false;
  });

  SystemWatchAidsCoordinator create({
    Directory? directory,
    SystemImageClipboard? clipboard,
    SystemFolderOpener? folder,
    AudioCoordinator? audio,
    Future<void> Function()? pause,
  }) {
    aids = SystemWatchAidsCoordinator(
      playerBackend: backend,
      settingsStore: AppSettingsStore(persistToDisk: false),
      wakeLock: Win32WakeLock(backend: _WakeLock()),
      eventProbe: probe,
      audioCoordinator: audio,
      imageClipboard: clipboard,
      folderOpener: folder,
      readPlaybackPreferences: () => preferences,
      readIsPlaying: () => playing,
      now: () => now,
      pausePlayback: pause ?? () async {
        await backend.pause();
        playing = false;
        aids.onPlaybackActiveChanged(false);
      },
      screenshotDirectory: directory,
      screenshotFallbackDirectory: directory,
      publishToast: (title, {subtitle, kind = VelaToastKind.info}) {
        toasts.add(VelaToastMessage(id: toasts.length, title: title, subtitle: subtitle, kind: kind));
      },
      publishActionToast: (title, {subtitle, kind = VelaToastKind.info,
          required actionLabel, required onAction}) {
        toasts.add(VelaToastMessage(id: toasts.length, title: title, subtitle: subtitle,
          kind: kind, actionLabel: actionLabel, onAction: onAction));
      },
    );
    addTearDown(aids.dispose);
    addTearDown(backend.dispose);
    return aids;
  }

  void play() {
    playing = true;
    aids.onPlaybackActiveChanged(true);
  }

  testWidgets('idle, pause, disabled preferences and shutdown have zero wakes', (tester) async {
    var periodics = 0;
    final zone = Zone.current.fork(specification: ZoneSpecification(
      createPeriodicTimer: (self, parent, zone, duration, callback) =>
          parent.createPeriodicTimer(zone, duration, (timer) {
        periodics++;
        callback(timer);
      }),
    ));
    zone.run(create);
    await tester.pump(_tick);
    expect(periodics, 0);
    zone.run(play);
    await tester.pump(_tick);
    expect(periodics, 1);
    playing = false;
    aids.onPlaybackActiveChanged(false);
    await tester.pump(_tick);
    expect(periodics, 1);
    zone.run(play);
    preferences = preferences.copyWith(pauseOnSystemLock: false, pauseOnAudioDeviceDisconnect: false);
    aids.onPlaybackPreferencesChanged();
    await tester.pump(_tick);
    expect(periodics, 1);
    preferences = PlaybackPreferences.defaults;
    zone.run(aids.onPlaybackPreferencesChanged);
    await tester.pump(_tick);
    expect(periodics, 2);
    aids.onMediaClosed();
    await tester.pump(_tick);
    expect(periodics, 2);
    zone.run(play);
    aids.onUpdateShutdown();
    zone.run(play);
    await tester.pump(_tick);
    expect(periodics, 2);
  });

  testWidgets('unlock never resumes and a later lock still pauses', (tester) async {
    create();
    play();
    probe.locked = true;
    await tester.pump(_tick);
    expect(backend.pauses, 1);
    final lockReads = probe.lockReads;
    probe.locked = false;
    await tester.pump(_tick * 4);
    expect(backend.plays, 0);
    expect(probe.lockReads, lockReads);
    // A user can resume and immediately lock again before the first tick.
    play();
    probe.locked = true;
    await tester.pump(_tick);
    expect(backend.pauses, 2);
    expect(toasts.map((toast) => toast.title), everyElement(contains('锁屏')));
  });

  testWidgets('a wall-clock leap pauses without needing a lock event', (tester) async {
    create();
    play();
    now = now.add(const Duration(seconds: 20));
    await tester.pump(_tick);
    expect(backend.pauses, 1);
    expect(toasts.single.title, contains('休眠'));
  });

  testWidgets('unknown endpoint fails open and a subsequent change still pauses', (tester) async {
    create();
    play();
    probe.endpoint = null;
    await tester.pump(_tick);
    expect(backend.pauses, 0);
    probe.endpoint = 'speakers';
    await tester.pump(_tick);
    expect(backend.pauses, 1);
  });

  testWidgets('selected device loss is discovered even with the same default endpoint', (tester) async {
    final audio = AudioCoordinator(playerBackend: backend, persistToDisk: false);
    addTearDown(audio.dispose);
    await audio.applyOnBackendReady();
    await audio.setAudioDevice('wasapi/A');
    create(audio: audio);
    play();
    backend.deviceList = '[]';
    await tester.pump(_tick);
    expect(backend.pauses, 1);
    expect(backend.writes.last, ('audio-device', 'auto'));
    expect(toasts.single.subtitle, contains('安全音频输出'));
  });

  test('WASAPI invalidation pauses before fallback, without waiting for a poll', () async {
    final audio = AudioCoordinator(playerBackend: backend, persistToDisk: false);
    addTearDown(audio.dispose);
    await audio.applyOnBackendReady();
    await audio.setWasapiExclusive(true);
    await audio.setSpdifEnabled(true);
    create(audio: audio);
    play();
    backend.events.clear();
    expect(aids.handleBackendLog(_log('Opening default endpoint')), isFalse);
    expect(aids.handleBackendLog(_log('AUDCLNT_E_DEVICE_INVALIDATED')), isTrue);
    expect(backend.events, ['pause']);
    await pumpEventQueue();
    expect(backend.events.take(3), ['pause', 'audio-exclusive=no', 'audio-spdif=']);
    expect(toasts.single.title, contains('音频设备'));
    expect(aids.handleBackendLog(_log('device removed')), isFalse);
  });

  testWidgets('disposing while an audio list query is pending drops stale decisions', (tester) async {
    final audio = AudioCoordinator(playerBackend: backend, persistToDisk: false);
    addTearDown(audio.dispose);
    await audio.applyOnBackendReady();
    await audio.setAudioDevice('wasapi/A');
    create(audio: audio);
    play();
    final pending = Completer<String>();
    backend.pendingDevices = pending;
    probe.endpoint = 'other';
    await tester.pump(_tick);
    expect(backend.deviceReads, 2);
    aids.dispose();
    pending.complete('[]');
    await tester.pump(_tick);
    expect(backend.pauses, 0);
    expect(toasts, isEmpty);
  });

  Future<void> serialize(Future<void> Function() operation) => operation();

  test('a throwing clipboard still publishes the saved path and directory action', () async {
    final directory = await Directory.systemTemp.createTemp('vela_screenshots_');
    addTearDown(() => directory.delete(recursive: true));
    final folder = _Folder();
    create(directory: directory, clipboard: _Clipboard((_) async => throw StateError('busy')),
      folder: folder);
    final path = await aids.captureScreenshot(includeSubtitles: true, isCurrent: () => true,
      serialize: serialize, copyToClipboard: true);
    expect(await File(path!).length(), greaterThan(0));
    expect(backend.commands, hasLength(1));
    final toast = toasts.single;
    expect(toast.title, '截图已保存');
    expect(toast.actionLabel, '打开目录');
    expect(toast.subtitle, isNot(contains('剪贴板')));
    toast.onAction!.call();
    expect(folder.paths, [path]);
  });

  test('concurrent screenshots serialize and dispose suppresses a pending copy toast', () async {
    final directory = await Directory.systemTemp.createTemp('vela_screenshots_');
    addTearDown(() => directory.delete(recursive: true));
    final copyStarted = Completer<void>();
    final copied = Completer<bool>();
    create(directory: directory, clipboard: _Clipboard((_) {
      copyStarted.complete();
      return copied.future;
    }));
    var tail = Future<void>.value();
    Future<void> queue(Future<void> Function() operation) => tail = tail.then((_) => operation());
    final first = aids.captureScreenshot(includeSubtitles: false, isCurrent: () => true,
      serialize: queue, copyToClipboard: true);
    final second = aids.captureScreenshot(includeSubtitles: false, isCurrent: () => true,
      serialize: queue);
    await copyStarted.future;
    aids.dispose();
    copied.complete(true);
    final paths = await Future.wait([first, second]);
    expect(await File(paths.first!).exists(), isTrue);
    expect(paths.last, isNull);
    expect(backend.commands, hasLength(1));
    expect(toasts, isEmpty);
  });

  testWidgets('external mpv pause on endpoint switch still publishes disconnect toast', (tester) async {
    create();
    play();
    // Normal pause with unchanged endpoint must stay silent.
    playing = false;
    aids.onPlaybackActiveChanged(false);
    await tester.pump();
    expect(toasts, isEmpty);

    // Resume playback, then simulate mpv pausing immediately when default endpoint changes.
    play();
    probe.endpoint = 'speakers-usb';
    playing = false;
    aids.onPlaybackActiveChanged(false);
    await tester.pump();
    expect(toasts, hasLength(1));
    expect(toasts.single.title, contains('音频'));

    // Log arriving right after external pause still triggers disconnect handling.
    toasts.clear();
    now = now.add(const Duration(seconds: 3));
    play();
    playing = false;
    aids.onPlaybackActiveChanged(false);
    expect(aids.handleBackendLog(_log('AUDCLNT_E_DEVICE_INVALIDATED')), isTrue);
    await tester.pump();
    expect(toasts, hasLength(1));
  });
}

BackendLogEntry _log(String message) => BackendLogEntry(
  prefix: 'ao/wasapi', message: message, level: BackendLogLevel.warn, timestamp: DateTime.utc(2026),
);

class _Probe implements SystemPlaybackEventProbe {
  bool locked = false;
  int lockReads = 0;
  String? endpoint = 'headphones';

  @override
  String? readDefaultAudioRenderEndpointId() => endpoint;

  @override
  bool isSessionLocked() {
    lockReads++;
    return locked;
  }
}

class _WakeLock implements WakeLockBackend {
  @override
  bool setExecutionState(int flags) => true;
}

class _Clipboard implements SystemImageClipboard {
  _Clipboard(this.copy);
  final Future<bool> Function(String path) copy;

  @override
  Future<bool> copyImageFileToClipboard(String pngFilePath) => copy(pngFilePath);
}

class _Folder implements SystemFolderOpener {
  final paths = <String>[];

  @override
  Future<bool> revealFileInFolder(String filePath) async {
    paths.add(filePath);
    return true;
  }
}

class _Backend extends ControlCenterFakePlayerBackend {
  final events = <String>[];
  final commands = <List<String>>[];
  final writes = <(String, String)>[];
  String deviceList = '[{"name":"wasapi/A","description":"USB"}]';
  Completer<String>? pendingDevices;
  int deviceReads = 0;
  int pauses = 0;
  int plays = 0;

  @override
  Future<void> pause() async {
    pauses++;
    events.add('pause');
  }

  @override
  Future<void> play() async {
    plays++;
  }

  @override
  Future<String?> getEngineProperty(String name) async {
    if (name != 'audio-device-list') return null;
    deviceReads++;
    final pending = pendingDevices;
    return pending == null ? deviceList : await pending.future;
  }

  @override
  Future<void> setEngineProperty(String name, String value) async {
    writes.add((name, value));
    events.add('$name=$value');
  }

  @override
  Future<void> sendEngineCommand(List<String> command) async {
    commands.add(command);
    await File(command[1]).writeAsBytes([1, 2, 3]);
  }
}
