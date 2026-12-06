import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier, kIsWeb;
import 'package:flutter/rendering.dart' show RendererBinding;
import 'package:flutter/scheduler.dart' show SchedulerBinding, SchedulerPhase;
import 'package:flutter/services.dart' show MouseCursor, SystemChannels, SystemMouseCursors;
import 'package:flutter/widgets.dart' show FlutterError, VoidCallback;

/// Signature for applying a platform system mouse cursor for [device].
typedef SystemCursorActivator = Future<void> Function(int device, String kind);

/// Pure predicate deciding whether the playback stage should hide the pointer.
bool shouldHidePlaybackCursor({
  required bool mediaVisible,
  required bool osdVisible,
  required bool autoHideLocked,
  required bool hasBlockingOverlay,
  required bool textInputFocused,
  required bool pointerInsideStage,
}) {
  return mediaVisible &&
      !osdVisible &&
      !autoHideLocked &&
      !hasBlockingOverlay &&
      !textInputFocused &&
      pointerInsideStage;
}

/// Manages playback cursor visibility and compensates for Windows stationary
/// pointer cases where `WM_SETCURSOR` does not re-fire without pointer motion.
class ShellCursorController {
  ShellCursorController({
    this._activateSystemCursor,
    this._refreshMouseTracker,
    this._isWindowsOverride,
  });

  final SystemCursorActivator? _activateSystemCursor;
  final VoidCallback? _refreshMouseTracker;
  final bool? _isWindowsOverride;

  final ValueNotifier<bool> _shouldHide = ValueNotifier<bool>(false);
  int _lastDeviceId = 0;
  bool _refreshScheduled = false;
  bool _disposed = false;

  ValueListenable<bool> get shouldHideListenable => _shouldHide;
  bool get shouldHide => _shouldHide.value;
  int get lastDeviceId => _lastDeviceId;
  MouseCursor get stageCursor =>
      _shouldHide.value ? SystemMouseCursors.none : MouseCursor.defer;

  bool get _shouldInvokePlatformChannel =>
      _isWindowsOverride ??
      (!kIsWeb &&
          Platform.isWindows &&
          !Platform.environment.containsKey('FLUTTER_TEST'));

  void recordDevice(int deviceId) {
    _lastDeviceId = deviceId;
  }

  /// Recomputes cursor visibility and dispatches a Windows stationary cursor
  /// refresh whenever visibility transitions (or [forceRefresh] is set).
  bool sync({
    required bool mediaVisible,
    required bool osdVisible,
    required bool autoHideLocked,
    required bool hasBlockingOverlay,
    required bool textInputFocused,
    required bool pointerInsideStage,
    int? deviceId,
    bool forceRefresh = false,
  }) {
    if (_disposed) return false;
    if (deviceId != null) {
      _lastDeviceId = deviceId;
    }

    final nextHide = shouldHidePlaybackCursor(
      mediaVisible: mediaVisible,
      osdVisible: osdVisible,
      autoHideLocked: autoHideLocked,
      hasBlockingOverlay: hasBlockingOverlay,
      textInputFocused: textInputFocused,
      pointerInsideStage: pointerInsideStage,
    );

    final changed = nextHide != _shouldHide.value;
    if (changed) {
      _shouldHide.value = nextHide;
    }
    if (changed || forceRefresh) {
      _applySystemCursor(
        _lastDeviceId,
        nextHide ? SystemMouseCursors.none.kind : SystemMouseCursors.basic.kind,
      );
      _scheduleMouseTrackerRefresh();
    }
    return nextHide;
  }

  void _applySystemCursor(int device, String kind) {
    final injected = _activateSystemCursor;
    if (injected != null) {
      unawaited(_safeInvoke(() => injected(device, kind)));
      return;
    }
    if (!_shouldInvokePlatformChannel) {
      return;
    }
    unawaited(
      _safeInvoke(
        () => SystemChannels.mouseCursor.invokeMethod<void>(
          'activateSystemCursor',
          <String, dynamic>{'device': device, 'kind': kind},
        ),
      ),
    );
  }

  Future<void> _safeInvoke(Future<void> Function() action) async {
    try {
      await action();
    } catch (_) {
      // Fail-open if the platform cursor channel is unavailable during shutdown.
    }
  }

  void _scheduleMouseTrackerRefresh() {
    if (_disposed || _refreshScheduled) return;
    if (_refreshMouseTracker == null && !_shouldInvokePlatformChannel) {
      return;
    }
    try {
      final scheduler = SchedulerBinding.instance;
      _refreshScheduled = true;
      scheduler.addPostFrameCallback((_) {
        _refreshScheduled = false;
        if (_disposed) return;
        final refresh =
            _refreshMouseTracker ??
            () => RendererBinding.instance.mouseTracker.updateAllDevices();
        refresh();
      });
      if (scheduler.schedulerPhase == SchedulerPhase.idle) {
        scheduler.ensureVisualUpdate();
      }
    } on FlutterError {
      // No Flutter binding initialized in headless unit tests.
    }
  }

  void dispose() {
    if (_disposed) return;
    final wasHidden = _shouldHide.value;
    _disposed = true;
    if (wasHidden) {
      _applySystemCursor(_lastDeviceId, SystemMouseCursors.basic.kind);
    }
    _shouldHide.dispose();
  }
}
