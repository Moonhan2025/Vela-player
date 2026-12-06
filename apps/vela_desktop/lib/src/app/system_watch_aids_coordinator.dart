import 'dart:async';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../config/vela_data_dir.dart';
import '../platform/win32_wake_lock.dart';
import '../ui/vela_toast.dart';
import 'app_settings_store.dart';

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
  }) : _wakeLock = wakeLock ?? Win32WakeLock(),
       _onRequestSystemSleep = requestSystemSleep;

  final PlayerBackend _playerBackend;
  final AppSettingsStore _settingsStore;
  final void Function(String, {String? subtitle, VelaToastKind kind}) _publishToast;
  final Win32WakeLock _wakeLock;
  final Future<void> Function()? _onRequestSystemSleep;
  final Directory? _screenshotDirectory;
  final Directory? _screenshotFallbackDirectory;
  final _sleepTimer = ValueNotifier(SleepTimerAction.off);
  bool _sleepTimerRunning = false;
  int _sleepTimerRevision = 0;
  Timer? _windowBoundsDebounce;
  int _windowBoundsSaveRevision = 0;
  bool _shuttingDown = false;
  bool _disposed = false;

  ValueListenable<SleepTimerAction> get sleepTimerNotifier => _sleepTimer;
  bool get sleepTimerRunning => _sleepTimerRunning;

  void setSleepTimerAction(SleepTimerAction action) {
    if (_disposed || _sleepTimer.value == action) return;
    _sleepTimerRevision++;
    _sleepTimer.value = action;
  }

  void onPlaybackActiveChanged(bool isPlaying) {
    if (_disposed) return;
    _wakeLock.setPlaybackActive(isPlaying && !_shuttingDown);
  }

  void onMediaCompleted({
    required Future<void> Function() persistProgress,
    required bool Function() canStart,
    required bool Function() canFinish,
    required Future<void> Function() releasePlayback,
    required Future<void> Function() quitApp,
  }) {
    final action = _sleepTimer.value;
    if (_disposed || action == SleepTimerAction.off ||
        _sleepTimerRunning || !canStart()) {
      return;
    }
    final revision = _sleepTimerRevision;
    _sleepTimerRunning = true;
    Future<void> run() async {
      try {
        await persistProgress();
        if (_disposed || revision != _sleepTimerRevision || !canStart()) return;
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
        if (!_disposed) _publishToast('无法执行睡眠定时操作', kind: VelaToastKind.error);
      } finally {
        _sleepTimerRunning = false;
        if (!_disposed && revision != _sleepTimerRevision) {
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
  }) async {
    if (_disposed || !isCurrent()) return null;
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
        if (!isCurrent()) return;
        try {
          await Directory(directory).create(recursive: true);
          var timestamp = DateTime.now();
          var file = _screenshotFile(directory, timestamp);
          while (await file.exists()) {
            timestamp = timestamp.add(const Duration(milliseconds: 1));
            file = _screenshotFile(directory, timestamp);
          }
          if (!isCurrent()) return;
          await _playerBackend.sendEngineCommand([
            'screenshot-to-file', file.path, mode,
          ]);
          if (await file.exists() && await file.length() > 0) {
            savedPath = file.path;
            _publishToast(
              '截图已保存',
              subtitle: p.basename(file.path),
              kind: VelaToastKind.success,
            );
            return;
          }
        } catch (_) {
          // Directory creation and the engine write can each fail.
        }
      }
      if (isCurrent()) {
        _publishToast('截图保存失败', kind: VelaToastKind.error);
      }
    });
    return savedPath;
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
