import 'dart:async';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../config/index.dart';
import 'danmaku_session/search_index.dart' show VelaToastKind;
import 'audio_coordinator.dart';

/// Owns desktop playback aids and window geometry persistence.
class SystemWatchAidsCoordinator {
  SystemWatchAidsCoordinator({
    required this._playerBackend,
    required this._settingsStore,
    required this._publishToast,
    Win32WakeLock? wakeLock,
    Future<void> Function()? requestSystemSleep,
    this._screenshotDirectory,
    this._screenshotFallbackDirectory,
    SystemAutoPausePolicy? autoPausePolicy,
    SystemPlaybackEventProbe? eventProbe,
    SystemImageClipboard? imageClipboard,
    SystemFolderOpener? folderOpener,
    this._audioCoordinator,
    this._pausePlayback,
    this._readPlaybackPreferences,
    this._readIsPlaying,
    this._publishActionToast,
    DateTime Function()? now,
  }) : _wakeLock = wakeLock ?? Win32WakeLock(),
       _onRequestSystemSleep = requestSystemSleep,
       _autoPausePolicy = autoPausePolicy ?? SystemAutoPausePolicy(),
       _eventProbe = eventProbe ?? (Platform.isWindows ? Win32SystemPlaybackEventProbe() : null),
       _imageClipboard = imageClipboard ?? Win32SystemImageClipboard(),
       _folderOpener = folderOpener ?? Win32SystemFolderOpener(),
       _now = now ?? DateTime.now;

  final PlayerBackend _playerBackend;
  final AppSettingsStore _settingsStore;
  final void Function(String, {String? subtitle, VelaToastKind kind}) _publishToast;
  final void Function(String, {
    String? subtitle,
    VelaToastKind kind,
    required String actionLabel,
    required VoidCallback onAction,
  })? _publishActionToast;
  final Win32WakeLock _wakeLock;
  final Future<void> Function()? _onRequestSystemSleep;
  /// Installed by the desktop root. An injected sleep service can also own
  /// the complete handoff itself (e.g. an external embedding).
  void Function(bool failed)? onSleepReturn;
  void reportSleepFailure() => _publishToast('无法执行睡眠定时操作', kind: VelaToastKind.error);
  final Directory? _screenshotDirectory;
  final Directory? _screenshotFallbackDirectory;
  final SystemAutoPausePolicy _autoPausePolicy;
  final SystemPlaybackEventProbe? _eventProbe;
  final SystemImageClipboard _imageClipboard;
  final SystemFolderOpener _folderOpener;
  final AudioCoordinator? _audioCoordinator;
  final Future<void> Function()? _pausePlayback;
  final PlaybackPreferences Function()? _readPlaybackPreferences;
  final bool Function()? _readIsPlaying;
  final DateTime Function() _now;

  static const _probeInterval = Duration(milliseconds: 500);
  static const _suspendTolerance = Duration(seconds: 4);
  static final _deviceLoss = RegExp(
    r'audclnt_e_device_invalidated|\bunplugged\b|'
    r'\b(?:device|endpoint)(?: is| was)? (?:removed|lost|invalidated|disconnected|unavailable)\b|'
    r'\b(?:removed|lost|invalidated|disconnected)\b.*\b(?:device|endpoint)\b',
    caseSensitive: false,
  );
  final _stopwatch = Stopwatch();
  Timer? _probeTimer;
  bool _playbackActive = false;
  bool _probing = false;
  bool _handlingDecision = false;
  int _mediaRevision = 0;
  DateTime? _lastWallClock;
  DateTime? _lastPlayingAt;
  Duration? _lastAwakeTime;
  Duration _lastElapsed = Duration.zero;
  String? _endpointId;
  List<String> _deviceNames = const [];
  final _sleepTimer = ValueNotifier(SleepTimerAction.off);
  bool _sleepTimerRunning = false;
  int _sleepTimerRevision = 0;
  ({Future<void> write, bool Function() current})? _savingCompletion;

  /// Capture before invalidating the active generation on permanent exit.
  Future<void>? get pendingCompletion {
    final pending = _savingCompletion;
    return pending != null && pending.current() ? pending.write : null;
  }
  Timer? _windowBoundsDebounce;
  int _windowBoundsSaveRevision = 0;
  bool _shuttingDown = false;
  bool _disposed = false;

  ValueListenable<SleepTimerAction> get sleepTimerNotifier => _sleepTimer;
  // A prior generation may still be persisting. Once release starts there
  // is no pending save and the timer owns the entire shutdown sequence.
  bool get sleepTimerRunning =>
      _sleepTimerRunning && (_savingCompletion?.current() ?? true);

  void setSleepTimerAction(SleepTimerAction action) {
    if (_disposed || _sleepTimer.value == action) return;
    _sleepTimerRevision++;
    _sleepTimer.value = action;
  }

  void onPlaybackActiveChanged(bool isPlaying) {
    if (_disposed) return;
    final wasPlaying = _playbackActive;
    final previousEndpoint = _endpointId;
    final nextActive = isPlaying && !_shuttingDown;
    if (nextActive) {
      _lastPlayingAt = _now();
    } else if (_handlingDecision) {
      _lastPlayingAt = null;
    } else if (wasPlaying) {
      _lastPlayingAt = _now();
    }
    _playbackActive = nextActive;
    _wakeLock.setPlaybackActive(nextActive);
    _updateProbing();
    if (wasPlaying &&
        !nextActive &&
        !_shuttingDown &&
        !_handlingDecision &&
        _playbackPreferences.pauseOnAudioDeviceDisconnect &&
        previousEndpoint != null) {
      final currentEndpoint = _eventProbe?.readDefaultAudioRenderEndpointId();
      if (currentEndpoint != null && currentEndpoint != previousEndpoint) {
        unawaited(_evaluateAudioEndpoint(
          currentEndpoint,
          _now(),
          treatAsPlaying: true,
        ));
      }
    }
  }

  /// Call after publishing a new playback preference snapshot.
  void onPlaybackPreferencesChanged() => _updateProbing();

  bool get _isPlaying => !_disposed && !_shuttingDown && _playbackActive &&
      (_readIsPlaying?.call() ?? true);
  PlaybackPreferences get _playbackPreferences =>
      _readPlaybackPreferences?.call() ?? _settingsStore.playbackPreferences;

  void _updateProbing() {
    final probe = _eventProbe;
    if (probe == null || !_isPlaying) {
      _stopProbing();
      return;
    }
    final prefs = _playbackPreferences;
    if (!prefs.pauseOnSystemLock && !prefs.pauseOnAudioDeviceDisconnect) {
      _stopProbing();
      return;
    }
    if (!prefs.pauseOnAudioDeviceDisconnect) _endpointId = null;
    if (_probeTimer != null) return;
    // Lock state may have changed while playback was paused and probing off.
    _autoPausePolicy.onSessionLockChanged(
      locked: false, isPlaying: true, pauseOnLockEnabled: prefs.pauseOnSystemLock,
    );
    _stopwatch..reset()..start();
    _lastElapsed = Duration.zero;
    _lastWallClock = _now();
    _lastAwakeTime = _readAwakeTime();
    _endpointId = prefs.pauseOnAudioDeviceDisconnect
        ? probe.readDefaultAudioRenderEndpointId() : null;
    _deviceNames = _audioCoordinator?.currentDeviceNames ?? const [];
    _probeTimer = Timer.periodic(_probeInterval, (timer) {
      if (!_isPlaying) {
        _stopProbing();
        return;
      }
      if (!_probing && !_handlingDecision) unawaited(_probe(probe, timer));
    });
  }

  void _stopProbing() {
    _probeTimer?.cancel();
    _probeTimer = null;
    _stopwatch.stop();
  }

  Duration? _readAwakeTime() {
    final probe = _eventProbe;
    return probe is Win32SystemPlaybackEventProbe ? probe.readAwakeTime() : null;
  }

  Future<void> _probe(SystemPlaybackEventProbe probe, Timer timer) async {
    _probing = true;
    try {
      final now = _now();
      final elapsed = _stopwatch.elapsed;
      final awakeTime = _readAwakeTime();
      final previousAwakeTime = _lastAwakeTime;
      final stopwatchDelta = elapsed - _lastElapsed;
      final awakeDelta = awakeTime != null && previousAwakeTime != null
          ? awakeTime - previousAwakeTime : stopwatchDelta;
      final wallDelta = now.difference(_lastWallClock!);
      _lastWallClock = now;
      _lastElapsed = elapsed;
      _lastAwakeTime = awakeTime;
      final prefs = _playbackPreferences;
      if (prefs.pauseOnSystemLock) {
        if (wallDelta > awakeDelta + _suspendTolerance ||
            stopwatchDelta > awakeDelta + _suspendTolerance) {
          await _applyDecision(_autoPausePolicy.onSystemSuspendOrResume(
            isPlaying: true, pauseOnLockEnabled: true,
          ));
          return;
        }
        final locked = probe.isSessionLocked();
        if (locked != null) {
          final decision = _autoPausePolicy.onSessionLockChanged(
            locked: locked, isPlaying: true, pauseOnLockEnabled: true,
          );
          if (decision.shouldPause) {
            await _applyDecision(decision);
            return;
          }
        }
      }
      if (!prefs.pauseOnAudioDeviceDisconnect) return;
      final endpoint = probe.readDefaultAudioRenderEndpointId();
      final audio = _audioCoordinator;
      if (audio != null && audio.configuredDeviceName != 'auto') {
        await audio.refreshAudioDevices();
      }
      if (!identical(_probeTimer, timer) || !_isPlaying) return;
      await _evaluateAudioEndpoint(endpoint, now);
    } catch (_) {
      // System event probes and playback commands can fail during shutdown.
    } finally {
      _probing = false;
    }
  }

  /// Returns true when the disconnect log is handled by the system policy.
  bool handleBackendLog(BackendLogEntry entry) {
    final prefix = entry.prefix.trim().toLowerCase();
    final now = _now();
    final recentlyPlaying = _lastPlayingAt != null &&
        now.difference(_lastPlayingAt!) <= const Duration(milliseconds: 1200);
    final eligible = !_disposed && !_shuttingDown && (_isPlaying || recentlyPlaying);
    if (!eligible || (prefix != 'ao/wasapi' && prefix != 'ao') ||
        !_deviceLoss.hasMatch(entry.message)) {
      return false;
    }
    unawaited(_evaluateAudioEndpoint(
      _endpointId,
      now,
      backendReportedDeviceLost: true,
      treatAsPlaying: true,
    ));
    return true;
  }

  Future<void> _evaluateAudioEndpoint(String? endpoint, DateTime now, {
    bool backendReportedDeviceLost = false,
    bool treatAsPlaying = false,
  }) async {
    if (_handlingDecision) return;
    final audio = _audioCoordinator;
    final devices = audio?.currentDeviceNames ?? const <String>[];
    final configuredDevice = audio?.configuredDeviceName ?? 'auto';
    // A failed query is unknown. Keep the last successful endpoint sample.
    final knownEndpoint = endpoint ?? _endpointId;
    final decision = _autoPausePolicy.onAudioEndpointChanged(
      previousDefaultEndpointId: _endpointId,
      currentDefaultEndpointId: knownEndpoint,
      previousDeviceNames: _deviceNames,
      currentDeviceNames: devices,
      configuredDeviceName: configuredDevice,
      isPlaying: treatAsPlaying || _isPlaying,
      pauseOnDisconnectEnabled: _playbackPreferences.pauseOnAudioDeviceDisconnect,
      wasapiExclusiveActive: audio?.isWasapiExclusiveActive ?? false,
      spdifActive: audio?.isSpdifActive ?? false,
      now: now,
      backendReportedDeviceLost: backendReportedDeviceLost,
    );
    final configuredDeviceLost = configuredDevice != 'auto' &&
        (!devices.contains(configuredDevice) || backendReportedDeviceLost);
    _endpointId = knownEndpoint;
    _deviceNames = devices;
    await _applyDecision(decision, configuredDeviceLost: configuredDeviceLost);
  }

  Future<void> _applyDecision(SystemAutoPauseDecision decision, {
    bool configuredDeviceLost = false,
  }) async {
    if (_handlingDecision || (!decision.shouldPause && !decision.requiresAudioSafeFallback)) return;
    _handlingDecision = true;
    final revision = _mediaRevision;
    bool isCurrent() => !_disposed && !_shuttingDown && revision == _mediaRevision;
    try {
      if (decision.shouldPause) {
        await (_pausePlayback ?? _playerBackend.pause)();
        if (!isCurrent()) return;
        onPlaybackActiveChanged(false);
      }
      final fellBack = decision.requiresAudioSafeFallback &&
          (await _audioCoordinator?.handleAudioOutputDisconnected(
            configuredDeviceLost: configuredDeviceLost,
          ) ?? false);
      final title = decision.toastTitle;
      if (decision.shouldPause && isCurrent() && title != null) {
        _publishToast(title, subtitle: fellBack ? '已切换至安全音频输出' : decision.toastSubtitle);
      }
    } catch (_) {
      // A playback command can race release of the backend.
    } finally {
      _handlingDecision = false;
    }
  }

  void onMediaCompleted({
    required Future<void> Function() persistProgress,
    required bool Function() canStart,
    required bool Function() canFinish,
    required Future<void> Function() releasePlayback,
    required Future<void> Function() quitApp,
  }) {
    onPlaybackActiveChanged(false);
    final action = _sleepTimer.value;
    if (_disposed || action == SleepTimerAction.off ||
        sleepTimerRunning || !canStart()) {
      return;
    }
    final revision = _sleepTimerRevision;
    _sleepTimerRunning = true;
    _savingCompletion = null;
    Future<void> run() async {
      var ownsTimer = true;
      var releasing = false;
      var recovering = false;
      var failed = false;
      try {
        final write = persistProgress();
        _savingCompletion = (write: write, current: canStart);
        try {
          await write;
        } finally {
          // A newer EOF can take ownership while this write is suspended.
          ownsTimer = identical(_savingCompletion?.write, write);
          if (ownsTimer) _savingCompletion = null;
        }
        if (!ownsTimer || _disposed || revision != _sleepTimerRevision || !canStart()) return;
        if (action == SleepTimerAction.systemSleep) {
          if (onSleepReturn == null && _onRequestSystemSleep == null) {
            setSleepTimerAction(SleepTimerAction.off);
            _publishToast('睡眠恢复尚未就绪，已取消休眠', kind: VelaToastKind.error);
            return;
          }
          recovering = onSleepReturn != null;
        }
        releasing = true;
        final release = releasePlayback();
        if (!_disposed) _sleepTimer.value = SleepTimerAction.off;
        await release;
        if (_disposed || !canFinish()) return;
        switch (action) {
          case SleepTimerAction.off:
            break;
          case SleepTimerAction.quitApp:
            await quitApp();
          case SleepTimerAction.systemSleep:
            await (_onRequestSystemSleep ?? _requestSystemSleep)();
        }
      } catch (_) {
        failed = true;
        if (ownsTimer && !_disposed && !recovering && (releasing || canStart())) {
          reportSleepFailure();
        }
      } finally {
        if (ownsTimer) _sleepTimerRunning = false;
        if (recovering && !_disposed && canFinish()) onSleepReturn?.call(failed);
        if (ownsTimer && !_disposed && revision != _sleepTimerRevision && canStart()) {
          onMediaCompleted(
            persistProgress: persistProgress,
            canStart: canStart,
            canFinish: canFinish,
            releasePlayback: releasePlayback,
            quitApp: quitApp,
          );
        }
      }
    }
    unawaited(run());
  }

  void cancelWindowBoundsSave() {
    _windowBoundsDebounce?.cancel();
    _windowBoundsDebounce = null;
    _windowBoundsSaveRevision++;
  }

  void onMediaClosed() {
    _mediaRevision++;
    _endpointId = null;
    _lastPlayingAt = null;
    _autoPausePolicy.reset();
    onPlaybackActiveChanged(false);
    cancelWindowBoundsSave();
  }

  void onUpdateShutdown() {
    _shuttingDown = true;
    onMediaClosed();
    setSleepTimerAction(SleepTimerAction.off);
  }

  Future<String?> captureScreenshot({
    required bool includeSubtitles,
    required bool Function() isCurrent,
    required Future<void> Function(Future<void> Function()) serialize,
    bool copyToClipboard = false,
  }) async {
    bool canContinue() => !_disposed && !_shuttingDown && isCurrent();
    if (!canContinue()) return null;
    final profile = Platform.environment['USERPROFILE']?.trim();
    final primary = _screenshotDirectory ??
        (profile == null || profile.isEmpty
            ? null
            : Directory(p.join(profile, 'Pictures', VelaDataDir.appFolderName)));
    final fallback = _screenshotFallbackDirectory ??
        Directory(VelaDataDir.current().child('screenshots'));
    final mode = includeSubtitles ? 'subtitles' : 'video';
    String? savedPath;
    await serialize(() async {
      for (final directory in {if (primary != null) primary.path, fallback.path}) {
        if (!canContinue()) return;
        try {
          await Directory(directory).create(recursive: true);
          var timestamp = DateTime.now();
          var file = _screenshotFile(directory, timestamp);
          while (await file.exists()) {
            timestamp = timestamp.add(const Duration(milliseconds: 1));
            file = _screenshotFile(directory, timestamp);
          }
          if (!canContinue()) return;
          await _playerBackend.sendEngineCommand([
            'screenshot-to-file', file.path, mode,
          ]);
          if (await file.exists() && await file.length() > 0) {
            savedPath = file.path;
            break;
          }
        } catch (_) {
          // Directory creation and the engine write can each fail.
        }
      }
      if (!canContinue()) return;
      final path = savedPath;
      if (path == null) {
        _publishToast('截图保存失败', kind: VelaToastKind.error);
        return;
      }
      var copied = false;
      if (copyToClipboard) {
        try {
          copied = await _imageClipboard.copyImageFileToClipboard(path);
        } catch (_) {
          // A platform adapter failure leaves the saved screenshot available.
        }
      }
      if (!canContinue()) return;
      final basename = p.basename(path);
      final subtitle = copied ? '$basename · 已复制到剪贴板' : basename;
      final publish = _publishActionToast;
      if (publish == null) {
        _publishToast('截图已保存', subtitle: subtitle, kind: VelaToastKind.success);
        return;
      }
      publish(
        '截图已保存',
        subtitle: subtitle,
        kind: VelaToastKind.success,
        actionLabel: '打开目录',
        onAction: () {
          if (!_disposed && !_shuttingDown) unawaited(_revealScreenshot(path));
        },
      );
    });
    return savedPath;
  }

  Future<void> _revealScreenshot(String path) async {
    try {
      await _folderOpener.revealFileInFolder(path);
    } catch (_) {
      // Explorer is optional once the screenshot has been saved.
    }
  }

  File _screenshotFile(String directory, DateTime time) {
    String pad(int value, int width) => value.toString().padLeft(width, '0');
    final date = '${pad(time.year, 4)}${pad(time.month, 2)}${pad(time.day, 2)}';
    final clock = '${pad(time.hour, 2)}${pad(time.minute, 2)}${pad(time.second, 2)}';
    return File(p.join(directory, 'vela_${date}_${clock}_${pad(time.millisecond, 3)}.png'));
  }


  void scheduleWindowBoundsSave() {
    if (_disposed || _shuttingDown || !_settingsStore.persistToDisk) return;
    cancelWindowBoundsSave();
    _windowBoundsDebounce = Timer(const Duration(milliseconds: 300), () {
      _windowBoundsDebounce = null;
      unawaited(saveWindowBounds());
    });
  }

  Future<void> saveWindowBounds() async {
    if (_disposed || !_settingsStore.persistToDisk) return;
    final revision = ++_windowBoundsSaveRevision;
    final host = _playerBackend.surfaceHost;
    final saved = await host.getWindowBounds();
    if (_disposed || revision != _windowBoundsSaveRevision || saved == null) return;
    final bounds = resolveRestorableWindowBounds(
      saved: saved,
      activeWorkAreas: await host.getMonitorWorkAreas(),
    );
    if (bounds != null && !_disposed && revision == _windowBoundsSaveRevision) {
      await _settingsStore.setWindowBounds(bounds);
    }
  }


  static Future<void> _requestSystemSleep() async {
    if (!Platform.isWindows) throw UnsupportedError('Windows system sleep');
    await Isolate.run(_suspendWindows);
  }

  static void _suspendWindows() {
    final kernel = ffi.DynamicLibrary.open('kernel32.dll');
    final security = ffi.DynamicLibrary.open('advapi32.dll');
    final power = ffi.DynamicLibrary.open('powrprof.dll');
    final suspend = power.lookupFunction<
        ffi.Uint8 Function(ffi.Uint8, ffi.Uint8, ffi.Uint8),
        int Function(int, int, int)>('SetSuspendState');
    final alloc = kernel.lookupFunction<ffi.Pointer<ffi.Void> Function(ffi.Uint32, ffi.UintPtr),
        ffi.Pointer<ffi.Void> Function(int, int)>('LocalAlloc');
    final free = kernel.lookupFunction<ffi.Pointer<ffi.Void> Function(ffi.Pointer<ffi.Void>),
        ffi.Pointer<ffi.Void> Function(ffi.Pointer<ffi.Void>)>('LocalFree');
    final process = kernel.lookupFunction<ffi.IntPtr Function(), int Function()>('GetCurrentProcess');
    final close = kernel.lookupFunction<ffi.Int32 Function(ffi.IntPtr),
        int Function(int)>('CloseHandle');
    final lastError = kernel.lookupFunction<ffi.Uint32 Function(), int Function()>('GetLastError');
    final openToken = security.lookupFunction<
        ffi.Int32 Function(ffi.IntPtr, ffi.Uint32, ffi.Pointer<ffi.IntPtr>),
        int Function(int, int, ffi.Pointer<ffi.IntPtr>)>('OpenProcessToken');
    final lookupPrivilege = security.lookupFunction<
        ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Pointer<ffi.Uint8>, ffi.Pointer<ffi.Uint32>),
        int Function(ffi.Pointer<ffi.Uint8>, ffi.Pointer<ffi.Uint8>, ffi.Pointer<ffi.Uint32>)>(
      'LookupPrivilegeValueA',
    );
    final adjust = security.lookupFunction<
        ffi.Int32 Function(ffi.IntPtr, ffi.Int32, ffi.Pointer<_WindowsTokenPrivileges>,
          ffi.Uint32, ffi.Pointer<_WindowsTokenPrivileges>, ffi.Pointer<ffi.Uint32>),
        int Function(int, int, ffi.Pointer<_WindowsTokenPrivileges>,
          int, ffi.Pointer<_WindowsTokenPrivileges>, ffi.Pointer<ffi.Uint32>)>(
      'AdjustTokenPrivileges',
    );

    final allocations = <ffi.Pointer<ffi.Void>>[];
    ffi.Pointer<T> allocate<T extends ffi.NativeType>(int size) {
      const zeroInitialize = 0x0040;
      final pointer = alloc(zeroInitialize, size);
      if (pointer == ffi.nullptr) throw StateError('LocalAlloc failed');
      allocations.add(pointer);
      return pointer.cast<T>();
    }

    var token = 0;
    try {
      const privilegeName = 'SeShutdownPrivilege';
      const queryAndAdjustPrivileges = 0x0008 | 0x0020;
      const privilegeEnabled = 0x0002;
      final tokenOut = allocate<ffi.IntPtr>(ffi.sizeOf<ffi.IntPtr>());
      if (openToken(process(), queryAndAdjustPrivileges, tokenOut) == 0) {
        throw StateError('OpenProcessToken failed (${lastError()})');
      }
      token = tokenOut.value;
      final name = allocate<ffi.Uint8>(privilegeName.length + 1);
      name.asTypedList(privilegeName.length).setAll(0, privilegeName.codeUnits);
      final luid = allocate<ffi.Uint32>(2 * ffi.sizeOf<ffi.Uint32>());
      if (lookupPrivilege(ffi.nullptr, name, luid) == 0) {
        throw StateError('LookupPrivilegeValue failed (${lastError()})');
      }
      final size = ffi.sizeOf<_WindowsTokenPrivileges>();
      final requested = allocate<_WindowsTokenPrivileges>(size);
      final previous = allocate<_WindowsTokenPrivileges>(size);
      final returnedLength = allocate<ffi.Uint32>(ffi.sizeOf<ffi.Uint32>());
      requested.ref
        ..count = 1
        ..luidLow = luid[0]
        ..luidHigh = luid[1]
        ..attributes = privilegeEnabled;
      try {
        final adjusted = adjust(token, 0, requested, size, previous, returnedLength);
        final error = lastError();
        if (adjusted == 0 || error != 0) {
          throw StateError('AdjustTokenPrivileges failed ($error)');
        }
        if (suspend(0, 0, 0) == 0) {
          throw StateError('SetSuspendState failed (${lastError()})');
        }
      } finally {
        if (previous.ref.count != 0) {
          adjust(token, 0, previous, 0, ffi.nullptr, ffi.nullptr);
        }
      }
    } finally {
      if (token != 0) close(token);
      for (final pointer in allocations) {
        free(pointer);
      }
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    onSleepReturn = null;
    _stopProbing();
    _wakeLock.dispose();
    cancelWindowBoundsSave();
    _sleepTimer.dispose();
  }
}

final class _WindowsTokenPrivileges extends ffi.Struct {
  @ffi.Uint32()
  external int count;

  @ffi.Uint32()
  external int luidLow;

  @ffi.Uint32()
  external int luidHigh;

  @ffi.Uint32()
  external int attributes;
}
