import 'dart:ffi';
import 'dart:io' show Platform;

typedef _SetThreadExecutionStateNative = Uint32 Function(Uint32 flags);
typedef _SetThreadExecutionStateDart = int Function(int flags);

/// Injectable platform boundary so tests never touch `kernel32.dll`.
abstract interface class WakeLockBackend {
  /// Applies [flags] on the calling thread and returns false on failure.
  bool setExecutionState(int flags);
}

class _Win32WakeLockBackend implements WakeLockBackend {
  _Win32WakeLockBackend() {
    try {
      _setThreadExecutionState = DynamicLibrary.open(
        'kernel32.dll',
      ).lookupFunction<_SetThreadExecutionStateNative,
          _SetThreadExecutionStateDart>('SetThreadExecutionState');
    } catch (_) {
      _setThreadExecutionState = null;
    }
  }

  _SetThreadExecutionStateDart? _setThreadExecutionState;

  @override
  bool setExecutionState(int flags) {
    final call = _setThreadExecutionState;
    if (call == null) return false;
    try {
      return call(flags) != 0;
    } catch (_) {
      return false;
    }
  }
}

/// Keeps the display and system awake while a video is playing.
///
/// `SetThreadExecutionState` is thread-affine, so [setPlaybackActive] and
/// [dispose] must run on the main (UI) isolate and never inside a worker
/// isolate. Platform failures are fail-open: playback is never blocked.
class Win32WakeLock {
  Win32WakeLock({WakeLockBackend? backend})
    : _backend =
          backend ?? (Platform.isWindows ? _Win32WakeLockBackend() : null);

  static const int esContinuous = 0x80000000;
  static const int esDisplayRequired = 0x00000002;
  static const int esSystemRequired = 0x00000001;

  /// Keeps both the display and the system awake during playback.
  static const int playbackFlags =
      esContinuous | esDisplayRequired | esSystemRequired;

  /// Restores the default thread execution state.
  static const int continuousFlags = esContinuous;

  final WakeLockBackend? _backend;
  bool? _applied;
  bool _disposed = false;

  bool get isActive => _applied == true;

  /// Applies or clears the playback wake lock. Idempotent per state change.
  /// Returns false when the platform rejected the request (fail-open).
  bool setPlaybackActive(bool active) {
    if (_disposed) return true;
    final backend = _backend;
    if (backend == null) return true;
    if (_applied == active) return true;
    final applied = backend.setExecutionState(
      active ? playbackFlags : continuousFlags,
    );
    if (applied) _applied = active;
    return applied;
  }

  /// Releases an active wake lock exactly once.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    final backend = _backend;
    if (backend != null && _applied == true) {
      backend.setExecutionState(continuousFlags);
    }
    _applied = false;
  }
}